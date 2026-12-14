// Filesystem fallback for app icons the platform theme cannot see
// (qs.common.theme, used by AppIcons).
//
// Qt resolves theme icons through a per-process index (QIconLoader) that is
// built the first time a name is asked for and never refreshed. An app
// installed after the shell started therefore keeps resolving to nothing
// until the shell restarts - the package's icon is on disk, the icon-theme
// cache is rebuilt by pacman, but this process still answers "no icon". No
// QML API invalidates that index, so the fix is to look on disk ourselves
// for the names the theme missed.
//
// Only the locations a package installs into are probed: hicolor (the
// fallback theme every icon theme inherits) and pixmaps. The user's own
// icon theme was already indexed at startup, and a mid-session miss is
// almost always a freshly installed package, so this finds exactly the icon
// a restart would have shown. Per candidate name, the order is: scalable
// SVG, then the largest fixed-size PNG, then pixmaps - and within each,
// icon roots in XDG precedence order (user data first).
//
// Pure JS, pragma library, no Qt imports, so the node suite drives it.
.pragma library

// Separates a record's key from its candidate names in one argv word. The
// unit separator cannot appear in an icon name or window class.
var US = "\u001f"

// Icon roots (…/icons, ~/.icons) and pixmap roots (…/pixmaps), in the XDG
// precedence order Qt itself searches: XDG_DATA_HOME, ~/.icons, then each
// XDG_DATA_DIRS entry (default /usr/local/share:/usr/share). Empty segments
// are skipped.
function roots(dataHome, dataDirs, home) {
  const h = home === undefined || home === null ? "" : String(home)
  const dh = dataHome ? String(dataHome) : (h !== "" ? h + "/.local/share" : "")
  const dirs = (dataDirs ? String(dataDirs) : "/usr/local/share:/usr/share")
    .split(":").filter(d => d !== "")
  const icons = []
  if (dh !== "") icons.push(dh + "/icons")
  if (h !== "") icons.push(h + "/.icons")
  for (const d of dirs) icons.push(d + "/icons")
  return { icons: icons, pixmaps: dirs.map(d => d + "/pixmaps") }
}

// A name the probe may turn into a path component: no separators, no
// leading dot (so no "..", no hidden files), no control characters.
function probeable(name) {
  const s = String(name ?? "")
  // eslint-disable-next-line no-control-regex
  return s !== "" && !s.startsWith(".") && !/[\/\u0000-\u001f\u007f]/.test(s)
}

// argv for one probe run. `records` is [{ key, cands: [name, ...] }]; a
// record whose key cannot travel on one output line, or that has no
// probeable candidate, is left out. Returns null when nothing is left, so
// the caller starts no process for an empty batch.
function argv(rootSet, records) {
  const words = []
  for (const r of records ?? []) {
    const key = String(r?.key ?? "")
    if (key === "" || /[\t\n\r\u001f]/.test(key)) continue
    const cands = (r.cands ?? []).map(String).filter(probeable)
    if (cands.length === 0) continue
    words.push([key].concat(cands).join(US))
  }
  if (words.length === 0) return null
  const script = [
    "shopt -s nullglob",
    "IFS=: read -r -a icons <<< \"$1\"",
    "IFS=: read -r -a pixmaps <<< \"$2\"",
    "shift 2",
    "for rec in \"$@\"; do",
    "  IFS=$'\\x1f' read -r -a f <<< \"$rec\"",
    "  hit=",
    "  for c in \"${f[@]:1}\"; do",
    "    for r in \"${icons[@]}\"; do",
    "      p=\"$r/hicolor/scalable/apps/$c.svg\"",
    "      [[ -f $p ]] && { hit=$p; break 2; }",
    "    done",
    "    best=0",
    "    for r in \"${icons[@]}\"; do",
    "      for p in \"$r\"/hicolor/*/apps/\"$c\".png; do",
    "        s=${p%/apps/*}; s=${s##*/}; s=${s%%x*}",
    "        [[ $s =~ ^[0-9]+$ ]] && (( s > best )) && { best=$s; hit=$p; }",
    "      done",
    "    done",
    "    [[ -n $hit ]] && break",
    "    for r in \"${pixmaps[@]}\"; do",
    "      for e in svg png; do",
    "        [[ -f $r/$c.$e ]] && { hit=$r/$c.$e; break 3; }",
    "      done",
    "    done",
    "  done",
    "  printf '%s\\t%s\\n' \"${f[0]}\" \"$hit\"",
    "done"
  ].join("\n")
  return ["/bin/bash", "-c", script, "app-icon-probe",
    (rootSet?.icons ?? []).join(":"), (rootSet?.pixmaps ?? []).join(":")].concat(words)
}

// One output line -> { key, url }. `url` is a file: URL, or "" when the
// probe found nothing for that key. null for a line that is not a record.
function parseLine(line) {
  const s = String(line ?? "")
  const tab = s.indexOf("\t")
  if (tab <= 0) return null
  const path = s.substring(tab + 1)
  return { key: s.substring(0, tab), url: path.startsWith("/") ? "file://" + path : "" }
}
