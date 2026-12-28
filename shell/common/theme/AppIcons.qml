pragma Singleton

// qmllint disable signal-handler-parameters
import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import Vibranium.Common.Core 1.0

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
// The platform leg has a stale-cache failure of its own: Qt builds its icon
// theme's file list once, so an icon installed mid-session (a package install
// writes the .desktop entry and the icon files) is invisible to
// Quickshell.iconPath until the shell restarts - and the unchecked overload
// answers that miss with an image://icon URL whose provider paints Qt's
// purple checkerboard. So a miss here is not final: _fileIcons is a third
// resolution leg over the live filesystem (name -> file path, built by one
// find over the theme chain, see _rescanFileIcons), consulted after the Qt
// leg and before any fallback. It is rebuilt when DesktopEntries reports a
// changed application set - the same edge the launcher rebuilds its index
// on - and swapped wholesale when the scan lands, which re-runs every
// binding that resolved against the old map, the same readiness shape
// Icons' boot scan uses for its assets. Entries the Qt leg can resolve never
// enter the scan, so the common case pays one find per install, not per icon.
Singleton {
  id: root

  readonly property string tag: "appIcons"

  // name + fallback + tone -> resolution descriptor: `{ asset: "<name>" }` for
  // a shipped glyph, `{ url: "<url>" }` for a platform icon, a file path or a
  // miss. The themed data URL is deliberately NOT stored here - it is rebuilt
  // through Icons.url on every call so it tracks the live palette. Mutated in
  // place for the reason BoundedCache documents: a caller binding calls url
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

  // Icon name -> live file URL for names the Qt platform leg cannot resolve
  // (see the header: a mid-session install is invisible to Qt's cached theme
  // list). Swapped wholesale when a filesystem rescan lands - never mutated
  // in place - because caller bindings read it inside url() and must
  // re-evaluate on the swap. Empty until the first scan settles.
  // Null-prototype, like _filePending below: a plain {} would answer
  // "constructor"/"toString" hits through Object.prototype for an icon
  // literally carrying such a name.
  property var _fileIcons: Object.create(null)

  // Scan bookkeeping, following the launcher's TryExec queue shape: a walk
  // already in flight is not aborted, a second request queues behind it and
  // runs on its exit, so no stale verdict is ever published by a killed run.
  property bool _fileScanQueued: false
  property var _filePending: ({})
  property var _fileScanChain: []
  property var _fileScanRoots: []
  property var _fileScanPixmaps: []

  // Resolved URL for one app or window identity, or "" when nothing
  // resolves. `fallback` is an optional icon name returned instead of ""
  // on a miss; without it a miss is "" so a caller can show a letter tile
  // or nothing rather than a broken texture. `colorKey` is an optional
  // palette key the shipped glyph is painted in, and "" and undefined are
  // the same leg of it: Icons.url paints foreground_0 by default but reads
  // "" as a real key and resolves Theme.color("") to #000000, so an absent
  // tone must reach it as undefined.
  function url(name, fallback, colorKey): string {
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
    // Read _fileIcons HERE, in url()'s own frame, before the cache lookup:
    // QML captures a binding's dependencies where the read physically
    // occurs, and the read inside _resolve (one frame deeper, behind
    // _resolveQt's probes) does not register - a binding over url() then
    // never re-evaluates when the filesystem map swaps, which is the whole
    // point of publishing it as a property. Icons.url reads _raw in its
    // own body for the same reason. Reading before the cache lookup keeps
    // the dependency on cache-hit evaluations too, so a later swap that
    // removes an icon still reaches every live binding. _resolve receives
    // the snapshot and reads its entries from it.
    const fileIcons = root._fileIcons
    let resolved = BoundedCache.get(root._cache, ck)
    if (resolved === undefined) {
      resolved = root._resolve(n, fb, tone, fileIcons)
      // A miss computed while a filesystem rescan is in flight must not be
      // memoised: the scan is about to publish the very answer this miss
      // lacks, and a cached miss would shadow it (the re-evaluation the
      // publish triggers would hit this entry and never reach _fileIcons).
      // Icons.url refuses the same way while its boot scan is pending.
      // The publish clears the cache as well, so this guard only has to
      // cover the window itself; a settled miss caches normally again.
      const isMiss = !resolved.asset && resolved.url === ""
      if (!(isMiss && (fileScanProc.running || root._fileScanQueued)))
        BoundedCache.put(root._cache, ck, resolved)
    }
    // Regenerate the themed URL on every call. Icons.url keys its data URL on
    // the resolved palette hex, so a theme switch rebuilds a shipped glyph's
    // URL while the identity above stays cached; the Theme.color read inside
    // Icons.url is what binds every caller to Theme.colors so it re-evaluates
    // on that switch. Platform icons keep their own artwork and bypass this.
    return resolved.asset ? Icons.url(resolved.asset, key) : resolved.url
  }

  // The shipped-asset and Qt platform legs. Kept separate from _resolve so
  // the filesystem rescan can ask "what would the first two legs answer"
  // without the third leg's answer hiding a name from the next scan.
  function _resolveQt(name, fallback, colorKey) {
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
    // Probe the recolor once to pick the shipped asset; url re-runs it on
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
    if (fallback !== "") return { url: String(Quickshell.iconPath(lower, fallback)) }
    return { url: "" }
  }

  function _resolve(name, fallback, colorKey, fileIcons) {
    // The fallback-less pass first: with a fallback supplied, the Qt leg
    // answers its generic icon on a miss and the filesystem leg below would
    // never be reached - a newly installed app would show the generic glyph
    // it was given as a courtesy instead of its own icon.
    let resolved = root._resolveQt(name, "", colorKey)
    if (resolved.asset || resolved.url !== "") return resolved
    // The Qt leg's miss is where a mid-session install lands (see the
    // header): the live filesystem map is consulted next, keyed on the name
    // and its lower case - the scan stores the on-disk spelling, the caller
    // may ask in another. A filesystem hit outranks the caller's generic
    // fallback, because it IS the icon that was asked for.
    const hit = fileIcons[name] ?? fileIcons[name.toLowerCase()]
    if (hit) return { url: hit }
    if (fallback !== "") resolved = root._resolveQt(name, fallback, colorKey)
    return resolved
  }

  // --- live-filesystem leg --------------------------------------------------
  //
  // The data dirs in XDG precedence order - the same roots the launcher's
  // TryExec scan walks for desktop entries, with /icons and /pixmaps under
  // each rather than /applications. XDG_DATA_HOME falls back to
  // ~/.local/share; an empty XDG_DATA_DIRS falls back to the standard pair.
  function _dataDirs() {
    const out = []
    const dh = String(Quickshell.env("XDG_DATA_HOME") ?? "")
    if (dh !== "") out.push(dh)
    else if (Paths.home !== "") out.push(Paths.home + "/.local/share")
    const dirs = String(Quickshell.env("XDG_DATA_DIRS") ?? "")
    const parts = (dirs !== "" ? dirs : "/usr/local/share:/usr/share").split(":")
    for (let i = 0; i < parts.length; i++) {
      if (parts[i] !== "") out.push(parts[i])
    }
    return out
  }

  // The icon names a filesystem walk could still settle: every desktop
  // entry's theme icon name the shipped and Qt legs both miss. Absolute
  // paths and file: URLs never reach a theme lookup, so they are not
  // candidates. The lower-case spelling rides along because the file on
  // disk is lower-case where a sender is not. Asked through _resolveQt -
  // the first two legs only - so a name the filesystem leg already settled
  // stays a candidate and is refound by the next walk instead of being
  // dropped from the map it was answering from.
  function _missingIconNames() {
    const apps = DesktopEntries.applications ? DesktopEntries.applications.values : []
    const seen = Object.create(null)
    const out = []
    const add = n => {
      if (n === "" || seen[n] === true) return
      seen[n] = true
      out.push(n)
    }
    for (let i = 0; i < apps.length; i++) {
      const n = String(apps[i].icon ?? "").trim()
      if (n === "" || n.startsWith("/") || n.startsWith("file:")) continue
      // Glob metacharacters would become find patterns rather than names,
      // and the two marker words would flip the scan script's mode; neither
      // can be a real theme icon name, so they simply never enter the walk.
      if (n === "--" || n === "--pixmaps--" || /[*?[]/.test(n)) continue
      if (seen["\u0000" + n] === true) continue
      seen["\u0000" + n] = true
      // A name the filesystem leg already settled stays a candidate (the
      // walk re-confirms the file still exists) without repaying the Qt
      // probe for it.
      if (root._fileIcons[n] || root._fileIcons[n.toLowerCase()]) {
        add(n)
        add(n.toLowerCase())
        continue
      }
      const r = root._resolveQt(n, "", "")
      if (!r.asset && r.url === "") {
        add(n)
        add(n.toLowerCase())
      }
    }
    return out
  }

  // Drop every memoised resolution and re-walk the filesystem for the names
  // the first two legs miss. The clear matters as much as the walk: a miss
  // memoised before its icon existed would shadow the map the walk builds.
  // The map swap on the walk's exit is the notification - the clear is
  // in-place and notifies nobody, by BoundedCache's design.
  function invalidate() {
    BoundedCache.clear(root._cache)
    root._fileRetryLeft = 1
    root._rescanFileIcons()
  }

  // One retry per invalidation, armed by invalidate() and spent by the
  // timer below: an installer that writes the .desktop entry before its
  // icon files lands the application edge before the icon exists, and
  // DesktopEntries watches only the applications dirs, so nothing else
  // would ever re-ask. A genuinely iconless entry pays one extra walk per
  // install event and then rests.
  property int _fileRetryLeft: 0
  property var _fileScanNames: []

  function _rescanFileIcons() {
    if (fileScanProc.running) {
      root._fileScanQueued = true
      return
    }
    root._fileScanQueued = false
    const names = root._missingIconNames()
    if (names.length === 0) {
      // Nothing for the walk to settle: a previously published map whose
      // names all resolved through the first legs (or whose entries were
      // removed) must still be retired with a swap, or bindings keep
      // serving files the current answer no longer stands behind.
      if (Object.keys(root._fileIcons).length > 0)
        root._fileIcons = Object.create(null)
      return
    }
    root._fileScanNames = names
    const dirs = root._dataDirs()
    const iconRoots = []
    const pixRoots = []
    for (let i = 0; i < dirs.length; i++) {
      iconRoots.push(dirs[i] + "/icons")
      pixRoots.push(dirs[i] + "/pixmaps")
    }
    if (Paths.home !== "") iconRoots.push(Paths.home + "/.icons")
    root._fileScanRoots = iconRoots
    root._fileScanPixmaps = pixRoots
    root._fileScanChain = []
    root._filePending = Object.create(null)
    const argv = ["/bin/bash", "-c", root._fileScanScript(), "appicons"]
      .concat(iconRoots).concat(["--pixmaps--"]).concat(pixRoots).concat(["--"]).concat(names)
    fileScanProc.command = argv
    fileScanProc.running = true
  }

  // One find over the live theme chain (the configured theme, its Inherits
  // breadth-first, hicolor last) plus the pixmaps dirs, restricted to the
  // candidate basenames. Matching is case-insensitive (-iname): the file on
  // disk may carry the titled spelling a lower-case sender cannot name
  // (org.nicotine_plus.Nicotine.svg), and the publish step's lower-case
  // alias is what the lookup keys on. Existence is re-asked of the filesystem itself -
  // `find` stats paths as it walks - so an icon written after this process
  // started is found, which is the whole point: Qt's theme list is the
  // stale copy, this walk is not. Roots and names arrive as argv (never
  // interpolated into the script), split by the two marker words, so an
  // icon name cannot become shell syntax. The chain rides back as the
  // first line so the scoring below ranks by the same order the walk used.
  function _fileScanScript() {
    return [
      "set -o pipefail",
      "roots=(); pix=(); names=(); mode=roots",
      "for a in \"$@\"; do",
      " if [[ $a == --pixmaps-- ]]; then mode=pix; continue; fi",
      " if [[ $a == -- ]]; then mode=names; continue; fi",
      " case $mode in",
      "  roots) roots+=(\"$a\");;",
      "  pix) pix+=(\"$a\");;",
      "  names) names+=(\"$a\");;",
      " esac",
      "done",
      "[[ ${#names[@]} -gt 0 ]] || exit 0",
      "theme=\"\"",
      "cfg=\"${XDG_CONFIG_HOME:-$HOME/.config}\"",
      "for f in \"$cfg/gtk-4.0/settings.ini\" \"$cfg/gtk-3.0/settings.ini\"; do",
      " [[ -f $f ]] || continue",
      " theme=$(sed -n 's/^gtk-icon-theme-name=//p' \"$f\" | head -n 1 | tr -d '\\r' | sed 's/^ *//; s/ *$//')",
      " [[ -n $theme ]] && break",
      "done",
      "if [[ -z $theme ]] && command -v gsettings > /dev/null 2>&1; then",
      " theme=$(gsettings get org.gnome.desktop.interface icon-theme 2>/dev/null | tr -d '\\r' | sed \"s/^'//; s/'$//; s/^ *//; s/ *$//\")",
      "fi",
      "if [[ -z $theme && -f \"$cfg/kdeglobals\" ]]; then",
      " theme=$(sed -n '/^\\[Icons\\]/,/^\\[/s/^IconTheme=//p' \"$cfg/kdeglobals\" | head -n 1 | tr -d '\\r' | sed 's/^ *//; s/ *$//')",
      "fi",
      "[[ -n $theme ]] || theme=hicolor",
      "declare -A seen=(); chain=(); queue=(\"$theme\")",
      "while [[ ${#queue[@]} -gt 0 ]]; do",
      " t=\"${queue[0]}\"; queue=(\"${queue[@]:1}\")",
      " [[ -n ${seen[$t]:-} ]] && continue",
      " seen[$t]=1; chain+=(\"$t\")",
      " inh=\"\"",
      " for r in \"${roots[@]}\"; do",
      "  f=\"$r/$t/index.theme\"; [[ -f $f ]] || continue",
      "  inh=$(awk '/^\\[Icon Theme\\]/{s=1;next} /^\\[/{s=0} s&&/^Inherits=/{sub(/^Inherits=/,\"\");print;exit}' \"$f\")",
      "  [[ -n $inh ]] && break",
      " done",
      " IFS=',' read -ra parts <<< \"$inh\"",
      " for p in \"${parts[@]}\"; do",
      "  p=$(printf %s \"$p\" | tr -d ' ')",
      "  [[ -n $p ]] && queue+=(\"$p\")",
      " done",
      "done",
      "[[ -n ${seen[hicolor]:-} ]] || chain+=(hicolor)",
      "printf '##THEMES\\t%s\\n' \"$(IFS=,; echo \"${chain[*]}\")\"",
      "dirs=()",
      "for t in \"${chain[@]}\"; do",
      " for r in \"${roots[@]}\"; do",
      "  [[ -d \"$r/$t\" ]] && dirs+=(\"$r/$t\")",
      " done",
      "done",
      "for r in \"${pix[@]}\"; do [[ -d \"$r\" ]] && dirs+=(\"$r\"); done",
      "[[ ${#dirs[@]} -gt 0 ]] || exit 0",
      "pat=(); first=1",
      "for n in \"${names[@]}\"; do",
      " [[ $first -eq 1 ]] || pat+=( -o )",
      " first=0",
      " pat+=( -iname \"$n.svg\" -o -iname \"$n.png\" -o -iname \"$n.xpm\" )",
      "done",
      "find \"${dirs[@]}\" \\( -type f -o -type l \\) \\( \"${pat[@]}\" \\) -print 2>/dev/null | sort",
      "exit ${PIPESTATUS[0]}"
    ].join("\n")
  }

  // Rank one matched file the way the theme search would: chain position
  // first (the configured theme before its inherits before hicolor, pixmaps
  // after all of them), then the earlier root, then the larger size bucket
  // (scalable above every fixed size), then svg over png over xpm. The
  // tuple compares lexicographically, smaller wins, so a found file is
  // only replaced by a strictly better-ranked one.
  function _fileRank(path) {
    const allRoots = root._fileScanRoots.concat(root._fileScanPixmaps)
    let rootIdx = allRoots.length
    let rest = path
    for (let i = 0; i < allRoots.length; i++) {
      const prefix = allRoots[i] + "/"
      if (path.startsWith(prefix)) {
        rootIdx = i
        rest = path.substring(prefix.length)
        break
      }
    }
    const segs = rest.split("/")
    const inPix = rootIdx >= root._fileScanRoots.length
    const chainIdx = root._fileScanChain.indexOf(segs[0])
    const themeIdx = (inPix || chainIdx < 0) ? root._fileScanChain.length : chainIdx
    // The size bucket segment: second in the usual <theme>/<size>/... layout,
    // but category-first themes put it third - take the first segment that
    // names a size wherever it sits in the first three.
    let size = 0
    if (!inPix) {
      for (let i = 1; i < segs.length && i < 4; i++) {
        if (segs[i].startsWith("scalable")) { size = 65535; break }
        const m = segs[i].match(/^(\d+)x\d+$/) || segs[i].match(/^(\d+)$/)
        if (m) { size = parseInt(m[1], 10); break }
      }
    }
    const ext = path.endsWith(".svg") ? 3 : path.endsWith(".png") ? 2 : 1
    return [themeIdx, rootIdx, -size, -ext]
  }

  function _rankLess(a, b) {
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) return a[i] < b[i]
    }
    return false
  }

  // Fold one matched path into the pending map, keeping the best-ranked
  // file per icon name. Keyed on the on-disk basename; the lower-case alias
  // is added when the scan publishes, below.
  function _offerFile(path) {
    const base = path.substring(path.lastIndexOf("/") + 1)
    const dot = base.lastIndexOf(".")
    if (dot <= 0) return
    const name = base.substring(0, dot)
    const rank = root._fileRank(path)
    const cur = root._filePending[name]
    if (!cur || root._rankLess(rank, cur.rank)) {
      // Percent-encode per segment: a raw concatenation puts a literal
      // #, ? or % from a home/dir name into the URL, where it truncates
      // or misparses the load. encodeURIComponent leaves "/" alone only
      // because it is applied segment by segment here.
      const url = "file://" + path.split("/").map(encodeURIComponent).join("/")
      root._filePending[name] = { url: url, rank: rank }
    }
  }

  // The application set is the install/remove edge: a package install is
  // the one moment a previously-missing icon can exist, and it is also the
  // moment a memoised miss must go. Invalidate here rather than in the
  // launcher so every consumer of this singleton - window icons included -
  // sees the same fresh answer.
  Connections {
    target: DesktopEntries

    function onApplicationsChanged() { root.invalidate() }
  }

  Process {
    id: fileScanProc

    stdout: SplitParser {
      onRead: data => {
        if (data.startsWith("##THEMES\t")) {
          root._fileScanChain = data.substring(9).split(",").filter(s => s !== "")
          return
        }
        if (data.startsWith("/")) root._offerFile(data.trim())
      }
    }

    // Publish the finished map wholesale - fresh containers, like Icons'
    // boot scan - so every binding that read _fileIcons re-evaluates against
    // the new answers in one turn. A failed walk keeps the previous map: a
    // transient find failure must not blank icons the last walk settled.
    // A queued request chains off the exit (the TryExec shape): setting
    // running on the Process whose onExited is still unwinding is deferred
    // out of the handler for the same reentrancy reason.
    onExited: code => {
      if (code === 0) {
        const map = Object.create(null)
        for (const name in root._filePending) {
          map[name] = root._filePending[name].url
          const lower = name.toLowerCase()
          if (map[lower] === undefined) map[lower] = root._filePending[name].url
        }
        // Clear BEFORE the swap: a miss memoised during the walk (the
        // launcher's new row is created while find runs) would otherwise
        // shadow the published map when the swap re-evaluates its binding.
        // The clear is in-place and silent; the swap below is the
        // notification that makes every reader re-resolve against both.
        BoundedCache.clear(root._cache)
        root._fileIcons = map
        // Spend the one armed retry if candidates are still unsettled (see
        // _fileRetryLeft): the icon may simply not have been written yet
        // when the walk passed. The queue below takes precedence in time -
        // a queued fresh walk supersedes the retry it was queued behind.
        if (root._fileRetryLeft > 0 && !root._fileScanQueued) {
          let unsettled = false
          for (let i = 0; i < root._fileScanNames.length; i++) {
            const n = root._fileScanNames[i]
            if (!map[n] && !map[n.toLowerCase()]) { unsettled = true; break }
          }
          if (unsettled) {
            root._fileRetryLeft = 0
            fileRetryTimer.restart()
          }
        }
      }
      root._filePending = Object.create(null)
      if (root._fileScanQueued) Qt.callLater(root._rescanFileIcons)
    }
  }

  // The single delayed retry for an installer that wrote its desktop entry
  // before its icon (see _fileRetryLeft). A real grace delay between two
  // filesystem writes, not an animation sync: the retry re-asks the
  // filesystem itself and publishes on the walk's own exit edge.
  Timer {
    id: fileRetryTimer
    interval: 2000
    // Not invalidate(): that re-arms the retry it just spent, and a
    // genuinely iconless entry would re-walk forever. Clear + rescan here;
    // the spent _fileRetryLeft (zeroed when the timer was armed) keeps the
    // retry to the one walk.
    onTriggered: {
      BoundedCache.clear(root._cache)
      root._rescanFileIcons()
    }
  }

  Component.onCompleted: root._rescanFileIcons()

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
      urlCacheEvictions: cache.evictions,
      fileIconCount: Object.keys(root._fileIcons).length
    }
  }
}
