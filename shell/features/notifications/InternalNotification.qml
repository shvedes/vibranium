import QtQml

// One notification the shell raises itself, in place of a D-Bus round trip.
//
// The property surface is the D-Bus Notification's own, because everything
// downstream reads either kind through those names and nothing asks where a
// notification came from: NotificationEntry connects to the change signals,
// Notifications._admit reads id/urgency/expireTimeout/hints, and _snapshotOf
// copies the content fields. A declared property gives its change signal for
// free, so the Connections block in NotificationEntry binds to this object
// exactly as it binds to a server-owned Notification.
//
// The difference is ownership. A server Notification is destroyed by the
// server the moment its client closes it; this object is owned by the QML
// engine and freed when the entry drops its last reference. Nothing here
// talks to D-Bus and nothing spawns a client, so `send()` is synchronous.
QtObject {
  id: root

  // The id the daemon tracks this notification under. Positive, because the
  // card treats a non-positive id as "no entry" (NotificationCard.hasEntry);
  // Notifications.send allocates from a private positive range the server
  // never reaches.
  property int id: 0
  // The caller's replacement slot, 0 for none. Unlike a D-Bus replaces_id
  // this is matched by the controller rather than the server, so a fixed
  // `replaceId` really does update one card in place.
  property int slot: 0

  property string summary: ""
  property string body: ""
  property string appName: "Vibranium"
  property string appIcon: ""
  property string desktopEntry: ""
  property string image: ""
  // The same hint map a client sends over D-Bus, keyed by hint name. The
  // card's progress, volume lane, tone, preview and replace tag all read it.
  property var hints: ({})
  // NotificationUrgency values: Low 0, Normal 1, Critical 2.
  property int urgency: 1
  // Milliseconds, -1 for the server default, 0 for never expire.
  property int expireTimeout: -1
  property var actions: []
  property bool hasActionIcons: false

  // Written by the daemon before admission. A server Notification declares
  // the same field so its client-side close can be deferred.
  property bool tracked: false
  readonly property bool internal: true

  // The same two close reasons the daemon uses for history: 1 expired,
  // 2 dismissed by the user. Emitted once, the way Notification.close() is.
  signal closed(int reason)

  property bool _closed: false

  // Replace this notification's content in place. Every property write emits
  // its own change signal, which is what NotificationEntry.touch() listens
  // for; a sender replacing a slot calls this instead of sending a new
  // notification.
  function adopt(content) {
    if (!content) return
    root.summary = String(content.summary ?? "")
    root.body = String(content.body ?? "")
    root.appName = String(content.appName ?? "Vibranium")
    root.appIcon = String(content.appIcon ?? "")
    root.desktopEntry = String(content.desktopEntry ?? "")
    root.image = String(content.image ?? "")
    root.hints = content.hints !== undefined && content.hints !== null ? content.hints : ({})
    // Only the three enum values are an urgency. A null, a word, a numeric
    // string or a number outside the enum is not one, and assigning it would
    // land as an out-of-range value the card has no vocabulary for.
    root.urgency = content.urgency === 0 || content.urgency === 1 || content.urgency === 2
      ? content.urgency
      : 1
    // Milliseconds, and only a finite number is one. null and "" are not 0:
    // Number() would turn both into "never expire", the opposite of what a
    // malformed value has to default to. Fractions truncate so the int property
    // does not depend on the engine's own rounding.
    const timeout = content.expireTimeout
    root.expireTimeout = typeof timeout === "number" && isFinite(timeout) ? Math.trunc(timeout) : -1
    root.actions = content.actions !== undefined && content.actions !== null ? content.actions : []
  }

  function dismiss() {
    root._close(2)
  }

  function expire() {
    root._close(1)
  }

  function _close(reason) {
    if (root._closed) return
    root._closed = true
    root.closed(reason)
  }
}
