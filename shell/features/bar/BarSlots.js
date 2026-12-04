// Static slot facts shared by the resident control and the visual runtime.
//
// These used to be two hand-maintained copies. A module added to one and not
// the other made the settings toggle silently refuse to enable it, which is
// exactly what happened when the Notifications slot was introduced. The
// runtime still owns the component map (QML objects cannot live here), but
// every fact a layout write and a render must agree on comes from this file.
//
// Read-only by contract: consumers assign slices or read the values, never
// mutate them. `.pragma library` keeps one instance for the shell.
.pragma library

// Slot id -> zone. Every static module is a standalone layout slot.
var zones = {
  workspaces: "left", privacy: "right", clock: "center", weather: "right",
  keyboardLayout: "right", bluetooth: "right", battery: "right",
  network: "right", printers: "right", powerProfile: "right",
  systemUpdates: "right", colorPicker: "right", nightLight: "right",
  nowPlaying: "right", notifications: "right", volume: "right",
  session: "right", tray: "right", downloader: "right"
}

// Slot id -> anchor slot id it must precede when enabled. An absent or
// unplaced anchor appends, so this is ordering advice rather than a
// requirement that the anchor exist.
var placeBefore = {
  tray: "keyboardLayout", privacy: "battery", weather: "session",
  keyboardLayout: "session", bluetooth: "network", battery: "network",
  network: "volume", printers: "session", downloader: "powerProfile",
  powerProfile: "session", systemUpdates: "session", colorPicker: "session",
  nightLight: "session", nowPlaying: "session", notifications: "caffeine",
  volume: "session"
}

// Always-on slots: no settings toggle, kept in their zone at boot. Empty
// today - a slot listed here is force-enabled even when the user's file
// predates it, which is also what makes it undisableable.
var permanent = {}

// Pinned slots: map of slot id -> zone it is pinned to. A pinned slot is
// non-rearrangeable and always resolves to the end of its pinned zone.
// Empty today: session and tray are ordinary draggable slots.
var pinned = {}

// Slot ids that carry no toggle but are not part of `permanent`: they are
// always enabled without being force-enabled at boot. Held as data so the
// layout normalizer (a pure library) never names a module itself.
var alwaysOn = ["workspaces"]

// Slot ids no registry entry serves. "microphone" is carried by older
// default layouts but no registry slot serves it; it is dropped on every
// write so an upgraded file heals instead of leaking a dead entry.
var stale = ["microphone"]

// Old persisted slot ids and their current names. The island module was
// renamed from VideoDownloader to Downloader; the layout key is the only
// thing that still carries the old name in a user's file.
var renamed = { videoDownloader: "downloader" }

// Services the bar materializes on demand rather than at boot. Membership is
// a claim about the service, not about this module: an id here is a service
// the boot drain skips and only the bar owner opens.
var gated = ["systemUpdates", "printers"]
