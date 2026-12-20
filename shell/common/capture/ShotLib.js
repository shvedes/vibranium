// Pure capture helpers: naming, suffix/mime mapping, clipboard URIs and
// notification copy. No shell access and no feature policy, so the capture
// service and the annotation views can both resolve it from the neutral
// capture library. Quoting delegates to the dependency-free Core.StringUtils.
//
// The rest of this file is the capture path's arithmetic and vocabulary,
// kept in the one neutral home so the service and the region overlay do not
// keep second copies of it:
// - the DPR chain (qtDpr, compositorScale, grabSourceSize, grabItemSize,
// sourceSizeMatches): logical selection coordinates are mapped onto
// physical frame pixels through these, and the two consumers of them
// read the same numbers rather than each mapping them by hand;
// - output identity (screenKey, matchScreen, pickFocusedScreen);
// - the flow sequencing guards the asynchronous capture callbacks are
// matched against. The guards are pure; the effects they gate stay in
// the service, which owns the processes, timers and windows.
.pragma library

.import Vibranium.Common.Core 1.0 as Core


// Qt's device pixel ratio, floored at 1 when the platform reports nothing
// usable. Used to size a grab target, never to map coordinates.
function qtDpr(value) {
  const q = Number(value)
  return Number.isFinite(q) && q > 0 ? q : 1
}

// The ratio that actually maps logical coordinates to frame pixels: the
// compositor scale for the monitor, falling back to Qt's own DPR. The
// compositor wins whenever it reports one, including 1 - a monitor at
// integer scale 1 on a HiDPI Qt session still has a logical-to-physical
// ratio of 2, and the frame a screencopy reports is the compositor's.
function compositorScale(monitorScale, qtRatio) {
  const s = Number(monitorScale)
  if (Number.isFinite(s) && s > 0) return s
  return qtDpr(qtRatio)
}

// The physical size a grab will read. Qt's sourceSize is the physical
// screencopy frame and is 0 until the first frame lands; the item size
// times the compositor scale is the same number before that.
function grabSourceSize(viewW, viewH, dpr, sourceW, sourceH) {
  return {
    width: sourceW > 0 ? sourceW : Math.round(viewW * dpr),
    height: sourceH > 0 ? sourceH : Math.round(viewH * dpr)
  }
}

// What the source size is expected to be for a window of this size.
// Floored at 1 so a not-yet-configured window compares against 1 instead
// of against 0 and never matches a 0x0 source.
function grabItemSize(viewW, viewH, dpr) {
  return {
    width: Math.max(1, Math.round(viewW * dpr)),
    height: Math.max(1, Math.round(viewH * dpr))
  }
}

// Does the reported source match the expected one? One pixel of slack
// absorbs the compositor rounding its own mode, which is what makes the
// reframe check right at a fractional scale: at 1.25 a 100px window is
// 125 exactly, at 1.5 it is 150, and at a scale Qt rounds but the
// compositor floors, the two can differ by one without the frame being
// soft. Anything past the tolerance is a scaled-down grab.
function sourceSizeMatches(expectedW, expectedH, actualW, actualH, tolerance) {
  const t = Number(tolerance) > 0 ? Number(tolerance) : 1
  return Math.abs(actualW - expectedW) <= t && Math.abs(actualH - expectedH) <= t
}

// Output identity for a PAIR of screens. The serial wins only when BOTH
// sides report one: a screen the compositor has not described yet falls
// back to the connector name together with the other side, because one
// screen's serial alone would be a key the other side cannot produce and
// a hotplug mid-capture would resolve to a stale object. "name:" alone is
// the unusable answer - an unnamed screen with no serial matches nothing.
function screenKey(candidate, other) {
  const aSerial = Core.StringUtils.textOf(candidate.serialNumber)
  const bSerial = Core.StringUtils.textOf(other.serialNumber)
  if (aSerial !== "" && bSerial !== "") return "serial:" + aSerial + "|" + bSerial
  return "name:" + Core.StringUtils.textOf(candidate.name)
}

// The live screen object for a captured one, or null when it is gone.
// Identity is compared before the key so a reconfigured screen resolves
// to its current object, and the mode size is part of the match so a
// resolution change reads as a different screen rather than the old one.
function matchScreen(candidate, screens) {
  if (candidate === null || candidate === undefined) return null
  const list = Core.StoreGuards.asList(screens)
  for (let i = 0; i < list.length; i++) {
    const current = list[i]
    if (current === candidate) return current
    const currentKey = screenKey(current, candidate)
    const otherKey = screenKey(candidate, current)
    if (currentKey !== "name:" && otherKey !== "name:"
      && currentKey === otherKey
      && current.width === candidate.width && current.height === candidate.height) return current
  }
  return null
}

// The focused output, or null. The monitor id is resolved by the caller,
// so this stays a pure walk of the screen list: a screen the compositor
// cannot map is not the focused one.
function pickFocusedScreen(screens, monitorIdOf, wantedId) {
  if (wantedId === null || wantedId === undefined) return null
  if (!Array.isArray(screens) || typeof monitorIdOf !== "function") return null
  for (let i = 0; i < screens.length; i++) {
    const m = monitorIdOf(screens[i])
    if (m !== null && m !== undefined && m.id === wantedId) return screens[i]
  }
  return null
}

// --- capture flow sequencing ---
// The identity an asynchronous capture callback is matched against. Both
// a job id and a flow id are required and both must still be the live
// ones: a callback from a flow that has since been released, or from a
// job a newer one replaced, is dropped instead of running against the
// capture that replaced it. A non-positive id is never live.
function flowLive(id, activeFlow) {
  const n = Number(id)
  return Number.isFinite(n) && n > 0 && n === Number(activeFlow)
}

function jobLive(jobId, activeJob, flowId, activeFlow) {
  const j = Number(jobId)
  const f = Number(flowId)
  if (!Number.isFinite(j) || j <= 0 || !Number.isFinite(f) || f <= 0) return false
  return j === Number(activeJob) && f === Number(activeFlow)
}

// A view request the service is still holding. A released id resolves to
// 0, so this is false for it - which is what keeps a late answer for a
// view that outlived its flow from running against the flow that
// replaced it.
function requestLive(id, current) {
  const n = Number(id)
  return Number.isFinite(n) && n > 0 && n === Number(current)
}

// Region identity, one predicate per branch: the live branch holds a
// grab job, the seeded branch holds a seed file, and both are matched
// against the request the contract is holding. currentSeed is compared
// by identity so an answer for a seed the service already discarded
// cannot be validated against its replacement.
function liveRegionIdentity(live, request, activeFlow) {
  if (live === null || live === undefined) return false
  if (request === null || request === undefined) return false
  const job = Number(live.jobId)
  if (!Number.isFinite(job) || job <= 0) return false
  if (Number(request.jobId) !== job) return false
  return Number(live.flowId) === Number(activeFlow)
}

function seedRegionIdentity(seed, currentSeed, request, activeFlow) {
  if (seed === null || seed === undefined) return false
  if (currentSeed !== seed) return false
  if (request === null || request === undefined) return false
  const job = Number(seed.jobId)
  if (!Number.isFinite(job) || job <= 0) return false
  if (Number(request.jobId) !== job) return false
  if (Number(seed.flowId) !== Number(activeFlow)) return false
  return String(request.url) === String(seed.url)
}

function grabTargetSize(sourceW, sourceH, reportedDpr) {
  const w = Math.max(1, Math.round(Number(sourceW) || 0))
  const h = Math.max(1, Math.round(Number(sourceH) || 0))
  const q = qtDpr(reportedDpr)
  return {
    width: Math.max(1, Math.ceil(w / q)),
    height: Math.max(1, Math.ceil(h / q))
  }
}

// The pixel size grabToImage actually writes for a target. Qt renders the
// target at the window's own effective DPR, so the file is the target
// scaled by it. That ratio is the window's, never Screen's: the two are
// different numbers whenever Qt's own ratio is already folded into the
// window's logical size, and a target divided by the wrong one comes back
// a fraction of the frame - a soft capture, and every selection mapped
// onto a grid smaller than the file it is cut from.
function grabResultSize(targetW, targetH, windowDpr) {
  const q = qtDpr(windowDpr)
  return {
    width: Math.max(1, Math.round((Number(targetW) || 0) * q)),
    height: Math.max(1, Math.round((Number(targetH) || 0) * q))
  }
}

// Epoch milliseconds keep capture names unique across sessions without a
// counter. The clock is passed in by the caller when it has already read it.
function fileStem(ms) {
  return "screenshot-" + String(ms == null ? Date.now() : ms)
}

// Canvas.save picks the encoder from the file suffix; "jpg" (not
// "jpeg") is the suffix it checks.
function suffixFor(fileType) {
  return fileType === "jpeg" ? "jpg" : "png"
}

// Decode local FileDialog URLs without treating reserved characters as
// path separators.
//
// The dialog hands over a URI it built, so a malformed escape means the value
// is not the URL it claims to be: the whole raw string is decoded first to keep
// that refusal, and the path itself comes from the shared FileUri decode so the
// localhost authority and the reserved characters are read one way only.
function pathFromFileUrl(value) {
  const raw = Core.StringUtils.textOf(value)
  if (!Core.FileUri.isFileUri(raw)) return ""
  try { decodeURIComponent(raw) } catch (e) { return "" }
  return Core.FileUri.pathOf(raw)
}

function mimeForPath(path) {
  const s = Core.StringUtils.textOf(path).toLowerCase()
  if (/\.(jpg|jpeg)$/.test(s)) return "image/jpeg"
  if (/\.webp$/.test(s)) return "image/webp"
  if (/\.bmp$/.test(s)) return "image/bmp"
  if (/\.(tif|tiff)$/.test(s)) return "image/tiff"
  if (/\.svg$/.test(s)) return "image/svg+xml"
  return "image/png"
}

function ensureImageSuffix(path, preferred) {
  const value = Core.StringUtils.textOf(path)
  if (/\.(png|jpg|jpeg|webp|bmp|tif|tiff)$/i.test(value)) return value
  return value + "." + suffixFor(preferred)
}

// Single-quote a shell word. Screenshots, runtime and XDG dirs can contain
// spaces; every wl-copy invocation below goes through sh -c redirection.
// The shortcut echo guard: a repeated trigger inside the window is the same
// press delivered twice, not a second capture. `lastMs` is the caller's own
// last accepted timestamp; this answers whether the press is an echo and the
// caller writes the timestamp back when it is not.
function echoGuard(now, lastMs, windowMs) {
  const n = Number(now)
  const last = Number(lastMs)
  const w = Number(windowMs)
  if (!isFinite(n)) return true
  const limit = isFinite(w) && w >= 0 ? w : 100
  return isFinite(last) && n - last >= 0 && n - last < limit
}

function sq(s) {
  return Core.StringUtils.shellQuote(s)
}

function fileUri(path) {
  return Core.FileUri.toUri(path, { keepExisting: true, blankNull: true })
}

// Chromium and Electron paste targets (browsers, Discord) only recognise
// image/png on the Wayland clipboard, and wl-copy offers a single MIME type.
// Offer PNG for every image: PNG files go straight through, other formats
// are transcoded by magick streaming to stdout, so no intermediate file is
// created and the source stays untouched. wl-copy buffers stdin before it
// claims the selection, so a one-shot caller may delete the source on exit.
function copyImageCmd(path) {
  if (mimeForPath(path) === "image/png")
    return ["sh", "-c", "wl-copy --type image/png < " + sq(path)]
  return ["sh", "-c", "magick " + sq(path) + " png:- | wl-copy --type image/png"]
}

// A saved file's address as text: one file:// URI is the whole payload of a
// text/uri-list offer, so file-aware targets paste the file while text
// targets paste the URI. No -n: wl-copy forks once it owns the payload, and
// the caller treats that exit as the completed copy.
function copyFileUriCmd(path) {
  return ["sh", "-c", "printf %s " + sq(fileUri(path)) + " | wl-copy --type text/uri-list"]
}

// Label map identical to the bash tool's notify case list.
function notifyBody(mode, saved) {
  const label = mode === "region" ? "Selected region"
    : mode === "window" ? "Window"
    : "Active screen"
  return label + (saved ? " saved to disk" : " captured")
}

// Window selection (Hyprland native IPC): each capturable toplevel becomes
// one output-local rect.
//
// `windows` is a list of plain records - the picker extracts them from
// HyprlandToplevel (lastIpcObject + dedicated properties); nothing here
// reads a QML type. `atX`/`atY` and `sizeW`/`sizeH` are window-logical
// pixels in the compositor's global layout space; `monitorX`/`monitorY`
// are the output's origin in that same space, so subtracting them yields
// output-local pixels. `monitorId` and `workspaceId` filter to windows
// rendered on this output and workspace (a null workspaceId disables the
// workspace check; mapped===false and hidden===true are always dropped).
// `border` grows every side before the clamp. Hyprland's
// `decoration:border_part_of_window` says whether the border is part of the
// window, so the caller passes `border_size` only when that option is on;
// at/size alone never include it.
//
// The rect is clamped to `outW`x`outH` (non-positive disables) and a
// window with no overlap is dropped. `className` and `address` pass through;
// `address` is the selector's stable identity. Returns fresh objects.
function windowRects(windows, monitorX, monitorY, monitorId, workspaceId, outW, outH, border) {
  const list = listOf(windows)
  const monX = num(monitorX, 0)
  const monY = num(monitorY, 0)
  const mon = num(monitorId, -1)
  const wantWs = workspaceId === null || workspaceId === undefined ? null : num(workspaceId, null)
  const clampW = num(outW, 0)
  const clampH = num(outH, 0)
  const grow = Math.max(0, num(border, 0))
  const result = []
  for (let i = 0; i < list.length; i++) {
    const w = list[i]
    if (w === null || typeof w !== "object" || Array.isArray(w)) continue
    if (w.mapped === false || w.hidden === true) continue
    if (num(w.monitor, -1) !== mon) continue
    if (wantWs !== null) {
      const ws = w.workspaceId === null || w.workspaceId === undefined ? null : num(w.workspaceId, null)
      if (ws !== wantWs) continue
    }
    const sizeW = num(w.sizeW, 0)
    const sizeH = num(w.sizeH, 0)
    if (sizeW <= 0 || sizeH <= 0) continue
    const rawX = num(w.atX, 0) - monX - grow
    const rawY = num(w.atY, 0) - monY - grow
    let x = rawX
    let y = rawY
    let w2 = sizeW + 2 * grow
    let h2 = sizeH + 2 * grow
    if (clampW > 0) {
      if (rawX + w2 <= 0 || rawX >= clampW) continue
      const left = Math.max(0, rawX)
      const right = Math.min(clampW, rawX + w2)
      x = left
      w2 = right - left
    }
    if (clampH > 0) {
      if (rawY + h2 <= 0 || rawY >= clampH) continue
      const top = Math.max(0, rawY)
      const bottom = Math.min(clampH, rawY + h2)
      y = top
      h2 = bottom - top
    }
    if (w2 <= 0 || h2 <= 0) continue
    result.push({
      x: x, y: y, w: w2, h: h2,
      className: Core.StringUtils.textOf(w.className),
      address: Core.StringUtils.textOf(w.address),
      fullscreen: w.fullscreen === true
    })
  }
  return result
}

// Flatten one HyprlandToplevel to the plain record windowRects consumes.
// Dedicated properties win for identity; raw lastIpcObject fields win for
// geometry and are the fallback when a property has not been reported.
// Hyprland's `fullscreen` is 0..3: 2 is fullscreen, 3 is maximize plus
// fullscreen, and 1 is maximize, which stays an ordinary selectable window.
function windowRecord(t) {
  if (t === null || t === undefined || typeof t !== "object" || Array.isArray(t)) return null
  const o = t.lastIpcObject !== null && t.lastIpcObject !== undefined
    && typeof t.lastIpcObject === "object" ? t.lastIpcObject : ({})
  const at = pair(o.at)
  const size = pair(o.size)
  const ws = o.workspace !== null && typeof o.workspace === "object" ? o.workspace : null
  let workspaceId = ws !== null && ws.id !== undefined ? Number(ws.id) : null
  if (workspaceId === null && t.workspace !== null && t.workspace !== undefined
    && t.workspace.id !== undefined) workspaceId = Number(t.workspace.id)
  let monitor = o.monitor !== undefined ? Number(o.monitor) : null
  if (monitor === null && t.monitor !== null && t.monitor !== undefined
    && t.monitor.id !== undefined) monitor = Number(t.monitor.id)
  const fs = num(o.fullscreen, 0)
  return {
    monitor: monitor !== null && isFinite(monitor) ? monitor : -1,
    workspaceId: workspaceId !== null && isFinite(workspaceId) ? workspaceId : null,
    mapped: o.mapped === undefined ? true : o.mapped === true,
    hidden: o.hidden === true,
    atX: Number(at[0]) || 0,
    atY: Number(at[1]) || 0,
    sizeW: Number(size[0]) || 0,
    sizeH: Number(size[1]) || 0,
    floating: o.floating === true,
    pinned: o.pinned === true,
    fullscreen: fs === 2 || fs === 3,
    className: String(o.class ?? ""),
    address: t.address !== undefined && t.address !== null ? String(t.address) : String(o.address ?? "")
  }
}

// The toplevel model's `.values` flattened to the records above. Invalid
// entries are dropped rather than null-filled, so every record is safe to
// read in a binding.
function windowRecords(values) {
  const list = listOf(values)
  const result = []
  for (let i = 0; i < list.length; i++) {
    const record = windowRecord(list[i])
    if (record !== null) result.push(record)
  }
  return result
}

// A QML list property (Hyprland.toplevels.values) and a JSON array
// (lastIpcObject.at/size) both cross into QML as array-like objects that
// Array.isArray rejects, while tests pass real arrays. Read either shape by
// index so a valid list never folds to an empty one.
function listOf(value) {
  if (Array.isArray(value)) return value
  if (value === null || value === undefined || typeof value !== "object") return []
  const length = Number(value.length)
  if (!isFinite(length) || length <= 0) return []
  const result = []
  for (let i = 0; i < length; i++) result.push(value[i])
  return result
}

// A QVariantList crosses into QML as an array-like value that
// Array.isArray rejects, so a pair is read by index rather than by type.
// A non-finite half folds to 0; windowRects then drops a window with no
// size, which is the shape a record without geometry takes.
function pair(value) {
  if (value === null || value === undefined) return [0, 0]
  const a = Number(value[0])
  const b = Number(value[1])
  return [isFinite(a) ? a : 0, isFinite(b) ? b : 0]
}

// Availability for the capture picker: one projection of the windows on the
// output's active workspace. `state` is the whole decision the picker gates
// on and the service re-reads at the pending-pick edge: "none" when there is
// no window to capture, "blocked" when a fullscreen window covers the
// workspace (a window shot would be the screen), and "select" when at least
// one ordinary window can be picked. One window is still a choice: the
// selector opens and the user picks it explicitly.
function windowChoices(windows, monitorX, monitorY, monitorId, workspaceId, outW, outH, border) {
  // The compositor lists windows back to front within each render pass.
  const stacked = listOf(windows).filter(w => w !== null && typeof w === "object")
  stacked.sort((a, b) => Number(a.floating === true) - Number(b.floating === true)
    || Number(a.floating === true && a.pinned === true)
      - Number(b.floating === true && b.pinned === true))
  const rects = windowRects(stacked, monitorX, monitorY, monitorId, workspaceId, outW, outH, border)
  let fullscreen = false
  for (let i = 0; i < rects.length; i++) {
    if (rects[i].fullscreen === true) fullscreen = true
  }
  let state = "select"
  if (rects.length === 0) state = "none"
  else if (fullscreen) state = "blocked"
  return { rects: rects, count: rects.length, fullscreen: fullscreen, state: state }
}

// Finite-number coercion with a fallback; non-numeric and non-finite
// inputs never propagate into rect arithmetic.
function num(value, fallback) {
  const n = Number(value)
  return typeof n === "number" && isFinite(n) ? n : fallback
}
