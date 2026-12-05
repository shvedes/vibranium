// Pure policy for the notification daemon: the timeout rule, the progress
// hint, the icon tone hint, the clock, and the two orderings
// a pile is built from. No Qt and no Quickshell imports, so every rule here is
// unit-drivable without a QML engine; Notifications.qml owns the objects these
// functions are asked about and nothing in this file owns one.
.pragma library

.import "../../common/math/Range.js" as Range
.import "../../common/text/Clock.js" as ClockFmt
.import "../../common/theme/DeviceIcons.js" as DeviceIcons
.import "../../common/collections/StoreGuards.js" as StoreGuards

// A notification with no deadline at all. The D-Bus `expire_timeout` of 0
// means "never expire", and a critical notification is persistent whatever it
// asked for, so both legs answer with this rather than with a number a Timer
// could use.
const NO_TIMEOUT = 0

// "There is no progress bar", as distinct from "there is a bar at 0%". A
// fraction would make the two the same number, and the card would have to
// guess which one it is looking at.
const NO_PROGRESS = -1

// The pile dock on one side: the bar's own dock, adopted by an open
// island's far edge when the island shares the pile's screen. `barDock` is
// the dock without any island (bar plus one rhythm margin); `sharing` is
// true only for an open island on the same screen; `islandEdge` is the
// island's far edge in pile coordinates (bottom edge for a top dock, top
// edge mirrored through the window height for a bottom dock); `margin` is
// the rhythm between island and pile. The max() is the whole policy: a
// smaller island never pulls the pile up into the bar, and garbage numbers
// fall back to the bar dock rather than parking the pile off screen.
function pileDock(barDock, sharing, islandEdge, margin) {
  const base = Number(barDock)
  const baseOk = isFinite(base) && base >= 0 ? base : 0
  if (sharing !== true) return baseOk
  const edge = Number(islandEdge)
  const gap = Number(margin)
  if (!isFinite(edge) || edge < 0) return baseOk
  const want = edge + (isFinite(gap) && gap > 0 ? gap : 0)
  return want > baseOk ? want : baseOk
}

// Whether an open island's footprint overlaps the pile's column, which is
// the only island that moves the pile. The pile is docked to the screen's
// right edge; an island in the centre of the bar shares the bar edge with
// the pile but not its column, so sliding the pile clear of it would drag
// every notification towards the middle of the screen for no overlap at all.
// Ranges are half-open: an island ending exactly where the pile starts does
// not overlap it, and a zero-width island is no footprint rather than an
// overlap.
function islandOverlapsPile(islandLeft, islandRight, pileLeft, pileRight) {
  const il = Number(islandLeft)
  const ir = Number(islandRight)
  const pl = Number(pileLeft)
  const pr = Number(pileRight)
  if (!isFinite(il) || !isFinite(ir) || !isFinite(pl) || !isFinite(pr)) return false
  return ir > il && pr > pl && il < pr && ir > pl
}

// Deadline in milliseconds, or 0 for none.
//
// `expireTimeout` is the raw D-Bus `expire_timeout`, in MILLIMECONDS; the
// generated Quickshell documentation calls the field seconds and is wrong,
// and `notify-send -t` is milliseconds too. The order of the legs is the
// policy: urgency wins outright (a critical notification is persistent by
// definition, so its timeout is not a request the daemon can accept), then
// the D-Bus "server default" (-1), then the client's own figure.
function timeoutMs(expireTimeout, isCritical, defaultMs) {
  if (isCritical === true) return NO_TIMEOUT
  const raw = Number(expireTimeout)
  const fallback = Number(defaultMs)
  const server = isFinite(fallback) && fallback > 0 ? fallback : NO_TIMEOUT
  // A value the client never sent is the same leg as -1 rather than a claim
  // that the notification is permanent: silence about the deadline is not a
  // request for no deadline.
  if (!isFinite(raw)) return server
  if (raw < 0) return server
  if (raw === 0) return NO_TIMEOUT
  return raw
}

// The deadline the daemon should hold a notification for, as the SENDER asked
// for it, independent of the D-Bus `expire_timeout`.
//
// `x-vb-timeout` exists for the one client shape a paused deadline breaks: a
// client that BLOCKS waiting for an action (`notify-send -A`) bounds that wait
// with its own `expire_timeout` and exits at that mark whether or not the
// daemon kept the notification open. A hover pause is exactly a daemon that
// keeps it open past that mark, so the card and its buttons outlive the
// process the click is supposed to reach, and the click lands on nothing. A
// sender that needs its buttons to survive a pause sends `-t` 0 - never
// expire, so the client waits with no timer of its own - and names the
// deadline it wants the daemon to keep here.
//
// Milliseconds, like every deadline in this file. A non-positive or unreadable
// value is no hint at all, so a notification without one is armed exactly the
// way it was before the hint existed.
function timeoutHintOf(hints) {
  if (!hints || typeof hints !== "object") return NO_TIMEOUT
  const raw = hints["x-vb-timeout"]
  if (raw === undefined || raw === null) return NO_TIMEOUT
  // A string is read as well as an int: the same hint can arrive through
  // `-h string:x-vb-timeout:3000` when a caller has only the string form.
  const n = Number(raw)
  if (!isFinite(n) || n <= 0) return NO_TIMEOUT
  return n
}

// What the daemon actually arms: the sender's own figure about the daemon's
// clock when it sent one, and the ordinary timeout policy otherwise. Critical
// urgency wins over both, for the reason it wins over the D-Bus figure in
// timeoutMs - a critical notification is persistent by definition.
function deadlineMs(expireTimeout, isCritical, defaultMs, hints) {
  if (isCritical === true) return NO_TIMEOUT
  const hinted = timeoutHintOf(hints)
  if (hinted > 0) return hinted
  return timeoutMs(expireTimeout, isCritical, defaultMs)
}

// The progress fraction in [0, 1], or NO_PROGRESS when the notification
// carries no progress hint.
//
// Both hint spellings are read, `value` first and then `progress`, because
// senders disagree about which one they send and a bar that hides a hint
// that was sent is worse than one that ignores a duplicate. Both are
// FRACTIONS by contract (`notify-send -h double:value:0.4` is 40%), but the
// de-facto volume convention sends PERCENTS (`-h int:value:42`); values
// above 1 are therefore read as percents and scaled down, so a volume
// stream does not clamp to a permanent 100%.
function progressOf(hints) {
  if (!hints || typeof hints !== "object") return NO_PROGRESS
  let raw = hints.value
  if (raw === undefined || raw === null) raw = hints.progress
  if (raw === undefined || raw === null) return NO_PROGRESS
  let n = Number(raw)
  if (!isFinite(n)) return NO_PROGRESS
  // Percent-scale input (e.g. int:value 0-100): scale to a fraction before
  // clamping. Fraction input (0-1) passes through unchanged.
  if (n > 1) n = n / 100
  // Clamped rather than trusted: a sender that streams past 1 must not fill
  // more than the bar, and one that streams below 0 must not run it
  // backwards. The value is still a fraction either way.
  return Range.clamp01(n)
}

// No volume lane: the `vol` snapshot field's answer when the sender sent no
// `x-vb-vol` hint. Kept distinct from the level 0, which is a real
// lane at silence, the same way NO_PROGRESS is distinct from a bar at 0%.
const VOL_NONE = -1

// The volume-lane level in percent, or VOL_NONE when the notification
// carries no volume hint.
//
// `x-vb-vol` is PERCENT-scale (0..100), the unit notify-send speaks
// in (`notify-send -h int:x-vb-vol:42`); unlike progressOf there is
// no fraction leg, so values are clamped, not rescaled - a double 0.5 is
// half a percent, not half the lane. Rounded to an int: the card reserves
// a three-digit percent column and the island tiers read thirds, neither
// of which has anything to say about fractions of a percent. A boolean or
// blank hint is no lane rather than a level, whatever Number() would make
// of it.
function volOf(hints) {
  if (!hints || typeof hints !== "object") return VOL_NONE
  const raw = hints["x-vb-vol"]
  if (typeof raw === "boolean") return VOL_NONE
  if (typeof raw === "string" && raw.trim() === "") return VOL_NONE
  if (raw === undefined || raw === null) return VOL_NONE
  const n = Number(raw)
  if (!isFinite(n)) return VOL_NONE
  return Math.round(Range.clamp(n, 0, 100))
}

// Lenient truth test for a hand-set boolean-ish hint: a boolean, a
// nonzero number, or a "true"/"1"/"yes" string (case- and
// space-insensitive). Everything else - including an absent hint - is
// false. One reading so every flag hint below answers the same way.
function isHintTrue(hints, key) {
  if (!hints || typeof hints !== "object") return false
  const raw = hints[key]
  if (typeof raw === "boolean") return raw
  if (typeof raw === "number") return isFinite(raw) && raw !== 0
  if (typeof raw === "string") {
    const s = raw.trim().toLowerCase()
    return s === "true" || s === "1" || s === "yes"
  }
  return false
}

// Whether the volume lane reads muted: the speaker tiers go volume-off and
// the icon takes the red accent, while the lane keeps filling to the level
// - the OSD's own split (OSD._iconFor vs the value it fills with).
function volMutedOf(hints) {
  return isHintTrue(hints, "x-vb-vol-muted")
}

// Whether the card hides its meta line (clock + sender) for this
// notification. An OSD-style card - title plus volume lane - has nothing to
// say about when it arrived, so the sender says so per notification
// (`-h boolean:x-vb-hide-meta:true`) instead of the daemon growing
// another global switch with settings UI to house it.
function hideMetaOf(hints) {
  return isHintTrue(hints, "x-vb-hide-meta")
}

// Level icon for a 0..1 volume fraction, canonicalized in
// common/theme/DeviceIcons.js so the card, the Audio service and the OSD
// resolve through one table instead of three mirrors.
function volIconFor(frac, muted) {
  return DeviceIcons.volumeIconFor(frac, muted)
}

// Wave groups kept opaque on the tiered volume-max glyph, canonicalized
// in common/theme/DeviceIcons.js for the same reason as volIconFor.
function volDimTiersFor(frac, muted) {
  return DeviceIcons.volumeDimTiersFor(frac, muted)
}

// The palette key the card paints a name-resolved icon in, or "" for the
// tone Icons.url already defaults to. The other hint reader, and shaped like
// it: "" whenever there is nothing to read.
//
// `x-vb-icon-color` is a palette KEY and not a hex because the card
// hands it to Icons.url, which resolves a key against the LIVE palette - so a
// card stays correctly toned across a theme switch, where a hex would be
// frozen to whatever the theme was when the hint was sent. The vocabulary is
// the palette's own keys and nothing rejects a key outside it: Icons.url
// paints whatever Theme.color answers for the key, and for a key the palette
// does not carry that answer is #000000, not the default foreground_0.
//
// The value is a string because the hint is declared as one on the wire
// (`notify-send -h string:x-vb-icon-color:orange`), and anything else
// under that name is not a palette key whatever the sender meant by it.
function iconColorOf(hints) {
  if (!hints || typeof hints !== "object") return ""
  const raw = hints["x-vb-icon-color"]
  if (typeof raw !== "string") return ""
  // Trimmed, so a hint of only whitespace is no tone rather than a key that
  // resolves to nothing.
  return raw.trim()
}

// The image a sender wants drawn as the notification's BODY, or "" for none.
//
// A different hint from the D-Bus `image-path`, which the card draws small
// beside the body as the sender's artwork. `x-vb-preview` is the thing the
// notification is ABOUT - a screenshot's own frame - and it takes the body's
// place rather than sitting next to it: at 330px wide the card can show enough
// of a capture to recognise it, and a 40px copy of it would be a stamp of a
// picture rather than a preview of one.
//
// A path (or any loadable URL) as a string, like iconColorOf: the hint is
// declared as a string on the wire (`-h string:x-vb-preview:/tmp/shot.png`),
// and anything else under that name is not an image.
function previewOf(hints) {
  if (!hints || typeof hints !== "object") return ""
  const raw = hints["x-vb-preview"]
  if (typeof raw !== "string") return ""
  return raw.trim()
}

// The synchronous replace tag a notification carries, or "" for none.
//
// The daemon-side replacement a numeric `notify-send -r ID` cannot give:
// Quickshell allocates a fresh server id for every Notify whose replaces_id
// matches nothing live (spec section 1.2 says the reply should echo a
// non-zero replaces_id, Quickshell 0.3.x returns nextId++ instead), so a
// fixed `-r 2` never stabilises - each send creates a new card. A tag does
// not depend on server ids at all: a new notification carrying the same tag
// retires the live card(s) carrying it, atomically, and the timer restarts.
//
// Three names, one meaning. `x-dunst-stack-tag` is the conventional
// stack-tag hint every `notify-send -h string:...` caller can already
// send, `x-canonical-private-synchronous` is the mako/notify-osd alias
// for the same slot, and `x-vb-tag` is the shell's own name for it. The
// first non-empty one wins, so a sender that sets both the standard hint
// and the alias does not key twice. String-only, like iconColorOf: the
// hint is declared as a string on the wire and anything else under these
// names is not a tag.
function replaceTagOf(hints) {
  if (!hints || typeof hints !== "object") return ""
  const keys = ["x-dunst-stack-tag", "x-canonical-private-synchronous", "x-vb-tag"]
  for (let i = 0; i < keys.length; i++) {
    const raw = hints[keys[i]]
    if (typeof raw !== "string") continue
    const tag = raw.trim()
    if (tag !== "") return tag
  }
  return ""
}

// The urgency an in-process send asks for, as the D-Bus enum number.
//
// The three wire words are accepted in any case, because a caller spelling
// `-u critical` should not have to know the integer. Numbers pass through
// only inside the enum; anything else is Normal, which is notify-send's own
// default and the value the card reads when a client sent no urgency.
function urgencyOf(value) {
  if (typeof value === "number") {
    if (value === 0 || value === 1 || value === 2) return value
    return 1
  }
  if (typeof value === "string") {
    const word = value.trim().toLowerCase()
    if (word === "low") return 0
    if (word === "critical") return 2
  }
  return 1
}

// The hint map an in-process send carries.
//
// `hints` is the caller's own map, copied rather than adopted: the daemon keeps
// the map on the notification for as long as the card lives, and a caller that
// reuses one object for a stream of sends must not mutate a card that is still
// on screen. The named options are the same hints in a plainer spelling - the
// progress bar, the volume lane, the tone, the preview, the meta line - and
// they win over an identical key in `hints` because they are the more direct
// statement. An absent option adds no key at all, so the card keeps its own
// default rather than reading a fabricated one.
function hintsFor(options) {
  const o = options && typeof options === "object" ? options : {}
  const source = o.hints && typeof o.hints === "object" && !Array.isArray(o.hints) ? o.hints : {}
  const hints = {}
  const keys = Object.keys(source)
  for (let i = 0; i < keys.length; i++) hints[keys[i]] = source[keys[i]]
  if (o.progress !== undefined && o.progress !== null) hints.value = o.progress
  if (o.vol !== undefined && o.vol !== null) hints["x-vb-vol"] = o.vol
  if (o.volMuted !== undefined && o.volMuted !== null) hints["x-vb-vol-muted"] = o.volMuted
  if (o.hideMeta !== undefined && o.hideMeta !== null) hints["x-vb-hide-meta"] = o.hideMeta
  if (o.preview !== undefined && o.preview !== null) hints["x-vb-preview"] = String(o.preview)
  if (o.iconColor !== undefined && o.iconColor !== null) hints["x-vb-icon-color"] = String(o.iconColor)
  const tag = o.tag === undefined || o.tag === null ? "" : String(o.tag).trim()
  if (tag !== "") hints["x-vb-tag"] = tag
  return hints
}

// The card's clock, canonicalized in common/text/Clock.js so the card
// and the bar clock share one format instead of two that look alike.
function clockLabel(atMs, use12h) {
  return ClockFmt.clockLabel(atMs, use12h)
}

// The array unchanged. Index 0 is the oldest, which is the order the
// controller stores every notification in, and this function names that
// invariant instead of restating it at each call site.
//
// Not a defensive copy: every caller has just built the array or owns it, and
// a copy per pile read would be an array the shell then has to garbage
// collect on every notification.
function arrivalOrder(entries) {
  return StoreGuards.asList(entries)
}

// Visual top-to-bottom order of the pile.
//
// Docked top, the newest goes at the HEAD: the column starts below the bar
// and grows downward, so the newest is the card nearest the bar and the pile
// reads newest-first. Docked bottom the column grows upward toward the bar, so
// the head is the OLDEST card and the newest sits nearest the bar; that is
// the same array, unreversed, and reversing it there would stack new
// notifications at the wrong end of the pile.
function pileOrder(entries, atTop) {
  const list = StoreGuards.asList(entries)
  if (atTop !== true) return list
  return list.slice().reverse()
}

// Visual order with no-deadline cards pinned to the bar end of the pile.
// Entries arrive oldest-first. Each bucket keeps its own arrival order,
// reversed at a top dock so its newest sits nearest the bar. The pinned bucket
// goes to index 0 at a top dock and to the last index at a bottom dock, which
// is the bar end in both cases. An entry changes buckets only by leaving the
// pile: `persistent` is frozen at admission so a replacement that changes the
// expiry hints keeps the card where it is.
function pinnedPileOrder(entries, atTop) {
  const list = StoreGuards.asList(entries)
  const pinned = []
  const moving = []
  for (let i = 0; i < list.length; i++) {
    const e = list[i]
    if (!e) continue
    if (e.persistent === true) pinned.push(e)
    else moving.push(e)
  }
  if (atTop === true) {
    return pinned.slice().reverse().concat(moving.slice().reverse())
  }
  return moving.concat(pinned)
}

// Newest first, bounded at `limit`.
//
// A notification whose id is already recorded is overwritten where it stands
// rather than appended: a `-r` replacement is the same notification with new
// content (the D-Bus server updates the object in place and emits nothing),
// so the history has to end up with ONE record of it. Appending would leave
// the old content in the history forever and push the newer record out of the
// bound.
//
// A snapshot carrying a replace tag additionally evicts every OTHER row
// carrying the same tag: a tag replacement arrives as a NEW server id (the
// old card is retired, see Notifications._admit), so id-overwrite alone
// would keep one row per streamed update and a volume drag would fill the
// history. One tag, one row - the tag is the notification's identity for
// history purposes, the server id only its current incarnation.
// The pile's geometry from its cards: every notifId's top offset plus the
// stack's own height. One walk per pile version - the caller caches the
// result and rebuilds it only when a card arrives, leaves, or reports a new
// height, because the walk is the whole of the layout question.
//
// A `vacating` card is one that is still drawn but has given its slot up: it
// keeps its own offset (so it does not jump while it fades) and stops taking
// space in the walk, so the cards after it move into that space. `drawn` is
// the lowest edge any card still reaches; the box is never shorter than that,
// because a pile that shrank out from under a card still on screen would be
// lying about its own geometry.
function pileGeometry(cards, spacing) {
  const list = Array.isArray(cards) ? cards : []
  const gap = Number(spacing)
  const step = isFinite(gap) ? gap : 0
  const byId = {}
  let y = 0
  let drawn = 0
  for (let i = 0; i < list.length; i++) {
    const e = list[i]
    const h = Number(e ? e.cardHeight : 0) || 0
    if (e) byId[Number(e.notifId)] = y
    if (y + h > drawn) drawn = y + h
    if (e && e.vacating) continue
    y += h + step
  }
  const stack = list.length === 0 ? 0 : y - step
  return { byId: byId, total: drawn > stack ? drawn : stack }
}

// One tracked entry by notification id, or null. The id is the server id,
// which is what a card action and an IPC verb name; a non-numeric id is no
// entry rather than a scan for NaN.
function entryById(tracked, id) {
  const wanted = Number(id)
  if (!isFinite(wanted)) return null
  const list = Array.isArray(tracked) ? tracked : []
  for (let i = 0; i < list.length; i++) {
    if (list[i] && Number(list[i].notifId) === wanted) return list[i]
  }
  return null
}

// The pile's summaries top to bottom, read off the drawn pile rather than the
// storage order. A card without a snapshot contributes the empty string, which
// keeps the index space aligned with the pile.
function pileSummaries(pile) {
  const list = Array.isArray(pile) ? pile : []
  const out = []
  for (let i = 0; i < list.length; i++) {
    const shot = list[i] ? list[i].snapshot : null
    out.push(shot && shot.summary !== undefined ? String(shot.summary) : "")
  }
  return out
}

function pushHistory(history, snapshot, limit) {
  const list = Array.isArray(history) ? history.slice() : []
  const cap = Number(limit)
  const max = isFinite(cap) && cap > 0 ? Math.floor(cap) : 0
  if (!snapshot || typeof snapshot !== "object") return list
  const id = Number(snapshot.id)
  const tag = typeof snapshot.replaceTag === "string" ? snapshot.replaceTag.trim() : ""
  if (tag !== "") {
    // Compaction, not splice-per-victim: a volume drag replaces one tag many
    // times, and each splice shifted the whole tail (quadratic in the tag's
    // rows). Kept rows are written back in place, then the length is cut.
    let kept = 0
    for (let i = 0; i < list.length; i++) {
      const row = list[i]
      if (!row || typeof row !== "object") {
        list[kept++] = row
        continue
      }
      if (isFinite(id) && Number(row.id) === id) {
        list[kept++] = row
        continue
      }
      const rowTag = typeof row.replaceTag === "string" ? row.replaceTag.trim() : ""
      if (rowTag !== tag) list[kept++] = row
    }
    list.length = kept
  }
  let at = -1
  if (isFinite(id)) {
    for (let i = 0; i < list.length; i++) {
      const row = list[i]
      if (row && Number(row.id) === id) {
        at = i
        break
      }
    }
  }
  if (at >= 0) list[at] = snapshot
  else list.unshift(snapshot)
  // Oldest out first: the bound is on how many records are kept, not on how
  // far back they reach, and dropping from the tail is the only end a
  // newest-first list can lose from.
  while (max > 0 && list.length > max) list.pop()
  return list
}
