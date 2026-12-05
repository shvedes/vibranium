// Probe: the in-process notification post.
//
// The suite runs this against a throwaway copy of the shell tree with exactly
// two environment seams, because the offscreen engine has no PanelWindow
// backend and the module import is eager:
//
//   * features/notifications/NotificationsView.qml is a bare Item. The view
//     is the only thing in the module that reaches a LayerSurface, and nothing
//     below draws a card.
//   * features/notifications/Notifications.qml loses its `import qs.services
//     as Core` line and its one `Core.Privacy.shareOn` read becomes `false`.
//     Importing qs.services constructs Screenshots, which reaches a
//     LayerSurface too. Forced-share DND is not this change's subject; manual
//     DND and the withdraw/flush path are still exercised.
//
// Everything else is the shipped file: send(), admission, slot and tag
// replacement, the deadline policy, the card bound, history and dismissal.
// The probe is white-box on purpose - it reads `_tracked`, `_liveShown` and
// `_overflow` to distinguish "still tracked for its exit fade" from "still on
// screen" - but every value under test is produced by the real code.
import QtQuick
import Quickshell
import qs.common
import qs.features.notifications as N

Item {
  id: probe
  width: 1
  height: 1

  readonly property var notifications: N.Notifications
  property string phaseError: ""
  property int shortId: 0
  property int hintId: 0
  property int pinId: 0
  property int critId: 0
  property int defId: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function newNotification() {
    return Qt.createQmlObject('import qs.features.notifications as N; N.InternalNotification {}', probe)
  }

  function entryOf(id) {
    return probe.notifications._entryById(id)
  }

  function adopted(o, urgency, timeout) {
    o.adopt({ urgency: urgency, expireTimeout: timeout })
    return o.urgency + "," + o.expireTimeout
  }

  // Drop everything and finish the exit fades synchronously. The view is a
  // stub, so no card will ever publish a fade edge; the entry's fallback timer
  // would otherwise drag every group out by a few hundred milliseconds.
  function wipe() {
    const all = probe.notifications._tracked.slice()
    probe.notifications.clear()
    for (let i = 0; i < all.length; i++) probe.notifications.noteExitDone(all[i])
    probe.notifications.clearHistory()
    probe.notifications.setDnd(false)
    probe.notifications.hoverPaused = false
  }

  function phaseDefaults() {
    const o = probe.newNotification()
    probe.kv("defaults.id", o.id)
    probe.kv("defaults.slot", o.slot)
    probe.kv("defaults.strings", JSON.stringify({
      summary: o.summary,
      body: o.body,
      appName: o.appName,
      appIcon: o.appIcon,
      desktopEntry: o.desktopEntry,
      image: o.image
    }))
    probe.kv("defaults.state", JSON.stringify({
      urgency: o.urgency,
      expireTimeout: o.expireTimeout,
      hintsEmpty: Object.keys(o.hints).length === 0,
      actionsEmpty: o.actions.length === 0,
      hasActionIcons: o.hasActionIcons,
      tracked: o.tracked,
      internal: o.internal,
      closed: o._closed
    }))

    let summarySignals = 0
    let urgencySignals = 0
    let hintSignals = 0
    let actionSignals = 0
    o.summaryChanged.connect(function () { summarySignals++ })
    o.urgencyChanged.connect(function () { urgencySignals++ })
    o.hintsChanged.connect(function () { hintSignals++ })
    o.actionsChanged.connect(function () { actionSignals++ })
    o.adopt({
      summary: 42,
      body: "body",
      appName: "App",
      appIcon: "icon",
      desktopEntry: "desk",
      image: "img",
      hints: { value: 0.5 },
      urgency: 2,
      expireTimeout: 2500,
      actions: [{ identifier: "open" }]
    })
    probe.kv("adopt.fields", JSON.stringify({
      summary: o.summary,
      body: o.body,
      appName: o.appName,
      appIcon: o.appIcon,
      desktopEntry: o.desktopEntry,
      image: o.image,
      urgency: o.urgency,
      expireTimeout: o.expireTimeout,
      hintValue: o.hints.value,
      actions: o.actions.length
    }))
    probe.kv("adopt.signals", summarySignals + "," + urgencySignals + "," + hintSignals + "," + actionSignals)

    o.adopt({ summary: "keep", urgency: 2, expireTimeout: 99 })
    o.adopt(null)
    o.adopt(undefined)
    probe.kv("adopt.noop", o.summary + "," + o.urgency + "," + o.expireTimeout)

    probe.kv("adopt.null", probe.adopted(o, null, null))
    probe.kv("adopt.empty", probe.adopted(o, "", ""))
    probe.kv("adopt.strings", probe.adopted(o, "2", "2500"))
    probe.kv("adopt.outofrange", probe.adopted(o, 7, true))
    probe.kv("adopt.zero", probe.adopted(o, 0, 0))
    probe.kv("adopt.fraction", probe.adopted(o, 1.5, 2500.9))
    probe.kv("adopt.nonfinite", probe.adopted(o, NaN, Infinity))

    o.adopt({ summary: "reset", hints: { a: 1 }, actions: [{ identifier: "x" }] })
    o.adopt({})
    probe.kv("adopt.reset", JSON.stringify({
      summary: o.summary,
      appName: o.appName,
      urgency: o.urgency,
      expireTimeout: o.expireTimeout,
      hints: Object.keys(o.hints).length,
      actions: o.actions.length
    }))

    const closeDismiss = []
    o.closed.connect(function (reason) { closeDismiss.push(reason) })
    o.dismiss()
    o.expire()
    o.dismiss()
    probe.kv("closed.dismiss", closeDismiss.join(",") + "," + o._closed)

    const p = probe.newNotification()
    const closeExpire = []
    p.closed.connect(function (reason) { closeExpire.push(reason) })
    p.expire()
    p.dismiss()
    probe.kv("closed.expire", closeExpire.join(",") + "," + p._closed)

    o.destroy()
    p.destroy()
  }

  function phaseSendBasics() {
    probe.wipe()
    probe.kv("send.empty", [
      probe.notifications.send(),
      probe.notifications.send(null),
      probe.notifications.send({}),
      probe.notifications.send({ summary: "" }),
      probe.notifications.send({ body: "" }),
      probe.notifications.send({ summary: null, body: null })
    ].join(","))

    const id = probe.notifications.send({
      summary: 42,
      body: "body",
      appIcon: "i",
      desktopEntry: "d",
      image: "m"
    })
    const entry = probe.entryOf(id)
    probe.kv("send.id.range", id >= probe.notifications.internalIdBase && id < probe.notifications.internalIdBase + 1000)
    probe.kv("send.entry", (entry !== null) + "," + (entry.notif.internal === true) + "," + (entry.notif.slot === 0))
    probe.kv("send.counts", probe.notifications.trackedCount + "," + probe.notifications.pile.length + "," + probe.notifications.historyCount)
    probe.kv("send.history", (probe.notifications.history[0].id === id) + "," + (probe.notifications.history[0].closedReason === 0))
    const s = entry.snapshot
    probe.kv("send.snapshot", JSON.stringify({
      summary: s.summary,
      body: s.body,
      appName: s.appName,
      appIcon: s.appIcon,
      desktopEntry: s.desktopEntry,
      image: s.image,
      urgency: s.urgency,
      expireTimeout: s.expireTimeout,
      progress: s.progress,
      vol: s.vol,
      volMuted: s.volMuted,
      hideMeta: s.hideMeta,
      preview: s.preview,
      iconColor: s.iconColor,
      replaceTag: s.replaceTag,
      actions: s.actions.length
    }))

    const id2 = probe.notifications.send({ summary: "second" })
    probe.kv("send.second", (id2 === id + 1) + "," + (probe.notifications.trackedCount === 2) + "," + (probe.notifications.pile.length === 2) + "," + (probe.notifications.historyCount === 2))
    probe.kv("send.order", (probe.notifications.history[0].summary === "second") + "," + probe.notifications.pile.some(function (e) { return e.snapshot.summary === "second" }))
  }

  function phaseReplace() {
    probe.wipe()
    const a = probe.notifications.send({ summary: "one", body: "1", replaceId: 3 })
    const b = probe.notifications.send({ summary: "two", body: "2", replaceId: "3" })
    const entry = probe.entryOf(b)
    probe.kv("replace.same", (a === b) + "," + (probe.notifications.trackedCount === 1) + "," + (probe.notifications.pile.length === 1) + "," + (probe.notifications.historyCount === 1))
    probe.kv("replace.content", entry.snapshot.summary + "," + entry.snapshot.body + "," + probe.notifications.history[0].summary)
    probe.kv("replace.revisions", entry.revisions > 1)
    probe.kv("replace.byid", probe.notifications.send({ summary: "three", replaceId: a }) === a)
    probe.kv("replace.trunc", probe.notifications.send({ summary: "four", replaceId: 3.9 }) === a)

    const n0 = probe.notifications.send({ summary: "new-zero", replaceId: 0 })
    const n1 = probe.notifications.send({ summary: "new-bool", replaceId: true })
    const n2 = probe.notifications.send({ summary: "new-string", replaceId: "abc" })
    probe.kv("replace.ignored", (n0 !== a) + "," + (n1 !== a) + "," + (n2 !== a) + "," + (n0 !== n1))
    probe.kv("replace.types", probe.entryOf(n0).notif.slot + "," + probe.entryOf(n1).notif.slot + "," + probe.entryOf(n2).notif.slot)

    probe.wipe()
    const x = probe.notifications.send({ summary: "x", replaceId: 9 })
    probe.notifications.dismiss(x)
    const y = probe.notifications.send({ summary: "y", replaceId: 9 })
    probe.kv("replace.after-dismiss", (y !== x) + "," + (probe.entryOf(y) !== null) + "," + (probe.entryOf(y).notif.slot === 9))
  }

  function phaseTimeoutCoercion() {
    probe.wipe()
    const emptyId = probe.notifications.send({ summary: "empty", timeoutMs: "" })
    const boolId = probe.notifications.send({ summary: "bool", timeoutMs: true })
    const strId = probe.notifications.send({ summary: "str", timeoutMs: "2500" })
    const nanId = probe.notifications.send({ summary: "nan", timeoutMs: NaN })
    const fracId = probe.notifications.send({ summary: "frac", timeoutMs: 2500.9 })
    const ids = [emptyId, boolId, strId, nanId, fracId]
    probe.kv("timeout.coerce", ids.map(function (id) {
      return probe.entryOf(id).snapshot.expireTimeout
    }).join(","))
    probe.kv("timeout.default-deadline", probe.entryOf(emptyId).deadlineMs + ","
      + probe.entryOf(boolId).deadlineMs + "," + probe.entryOf(strId).deadlineMs)
  }

  function phaseHints() {
    probe.wipe()
    const id = probe.notifications.send({
      summary: "hints",
      progress: 0.25,
      vol: 42,
      volMuted: true,
      hideMeta: true,
      preview: "/tmp/p.png",
      iconColor: "orange",
      hints: { custom: "x" }
    })
    const s = probe.entryOf(id).snapshot
    probe.kv("hints.snapshot", JSON.stringify({
      progress: s.progress,
      vol: s.vol,
      volMuted: s.volMuted,
      hideMeta: s.hideMeta,
      preview: s.preview,
      iconColor: s.iconColor
    }))
    probe.kv("hints.map", JSON.stringify(probe.entryOf(id).notif.hints))
  }

  function phaseTags() {
    probe.wipe()
    const a = probe.notifications.send({ summary: "a", tag: "vol", timeoutMs: 5000 })
    const arrived = probe.entryOf(a).arrivedAt
    const b = probe.notifications.send({ summary: "b", tag: "  vol ", progress: 0.5 })
    const entry = probe.entryOf(b)
    probe.kv("tag.same", (probe.notifications.trackedCount === 1) + "," + (probe.notifications.pile.length === 1) + "," + (probe.notifications.historyCount === 1))
    probe.kv("tag.id", (b !== a) + "," + (entry.notifId === b))
    probe.kv("tag.entry", entry.replaceTag + "," + entry.snapshot.summary + "," + entry.snapshot.progress)
    probe.kv("tag.clock", entry.arrivedAt === arrived)
    probe.kv("tag.history", (probe.notifications.history[0].id === b) + "," + (probe.notifications.history[0].replaceTag === "vol"))

    const c = probe.notifications.send({ summary: "c", replaceId: b })
    probe.kv("tag.slot-clears", (c === b) + "," + (probe.entryOf(c).replaceTag === "") + "," + (probe.entryOf(c).snapshot.replaceTag === ""))
    const d = probe.notifications.send({ summary: "d", tag: "vol" })
    probe.kv("tag.no-stale", (d !== b) + "," + probe.notifications.trackedCount)

    const t1 = probe.notifications.send({ summary: "t1", tag: "tag2", replaceId: 11 })
    const t2 = probe.notifications.send({ summary: "t2", tag: "tag2", replaceId: 12 })
    probe.kv("tag.slot-new", (t2 !== t1) + "," + probe.entryOf(t2).notif.slot)
    probe.kv("tag.slot-replace", probe.notifications.send({ summary: "t3", replaceId: 12 }) === t2)
  }

  function phaseDnd() {
    probe.wipe()
    probe.notifications.setDnd(true)
    probe.notifications.send({ summary: "held-a" })
    probe.notifications.send({ summary: "held-b" })
    probe.kv("dnd.held", probe.notifications.dnd + "," + probe.notifications.pile.length + "," + probe.notifications._held().length + "," + probe.notifications.trackedCount)
    probe.notifications.setDnd(false)
    probe.kv("dnd.flushed", probe.notifications.pile.length + "," + probe.notifications._held().length)
    probe.notifications.setDnd(true)
    probe.kv("dnd.withdrawn", probe.notifications.pile.length + "," + probe.notifications._held().length)
    probe.notifications.setDnd(false)
    probe.kv("dnd.returned", probe.notifications.pile.length)

    probe.wipe()
    probe.notifications.setDnd(true)
    const a = probe.notifications.send({ summary: "h1", replaceId: 5 })
    const b = probe.notifications.send({ summary: "h2", replaceId: 5 })
    probe.kv("dnd.replace", (a === b) + "," + probe.notifications.trackedCount + "," + probe.notifications.pile.length)
    probe.notifications.setDnd(false)
  }

  function phaseBounds() {
    probe.wipe()
    const ids = []
    for (let i = 1; i <= 10; i++) ids.push(probe.notifications.send({ summary: "b" + i, timeoutMs: 5000 }))
    probe.kv("bound.live", probe.notifications._liveShown().length)
    probe.kv("bound.leaving", probe.notifications._leaving() >= 2)
    probe.kv("bound.oldest", probe.entryOf(ids[0]).leaving + "," + probe.entryOf(ids[1]).leaving)
    probe.kv("bound.history", probe.notifications.historyCount + "," + probe.notifications.history.filter(function (r) { return r.closedReason === 1 }).length)
    const all = probe.notifications._tracked.slice()
    for (let i = 0; i < all.length; i++) probe.notifications.noteExitDone(all[i])
    probe.kv("bound.dropped", probe.notifications.trackedCount + "," + probe.notifications.pile.length)

    probe.wipe()
    const pins = []
    for (let i = 1; i <= 8; i++) pins.push(probe.notifications.send({ summary: "p" + i, timeoutMs: 0 }))
    const extra = probe.notifications.send({ summary: "p9", timeoutMs: 0 })
    probe.kv("bound.pinned", probe.notifications._liveShown().length + "," + probe.notifications._overflow().length + "," + probe.notifications.pile.length)
    probe.notifications.dismiss(pins[0])
    probe.kv("bound.promote", probe.notifications._overflow().length + "," + probe.entryOf(extra).overflow)
  }

  function phaseActions() {
    probe.wipe()
    const id = probe.notifications.send({ summary: "act" })
    probe.kv("action.none", probe.notifications.invokeAction(id, "anything"))
    probe.kv("action.handled", probe.notifications.markHandled(id) + "," + probe.notifications.trackedCount + "," + probe.notifications.historyCount)
    const first = probe.notifications.dismiss(id)
    // The id still exists while the card fades, so finish the fade before
    // asking whether the one-shot answer has become false.
    probe.notifications.noteExitDone(probe.notifications._entryById(id))
    const second = probe.notifications.dismiss(id)
    probe.kv("action.dismiss", first + "," + second + "," + probe.notifications.historyCount)

    probe.wipe()
    probe.notifications.send({ summary: "d1" })
    probe.notifications.send({ summary: "d2" })
    probe.kv("action.dismissAll", probe.notifications.dismissAll() + "," + probe.notifications.historyCount)

    probe.wipe()
    probe.notifications.send({ summary: "c1" })
    probe.notifications.send({ summary: "c2" })
    probe.kv("action.clear", probe.notifications.clear())

    probe.wipe()
    const cid = probe.notifications.send({ summary: "ch" })
    probe.notifications.clearHistory()
    probe.kv("history.clear-live", probe.notifications.historyCount)
    probe.entryOf(cid).notif.expire()
    probe.kv("history.stay-clear", probe.notifications.historyCount)
  }

  function phaseExec() {
    probe.wipe()
    probe.kv("exec.registered", Registry.get("notifications", "tag"))
    const id = Exec.notify("Exec hello", "exec body", {
      app: "Probe",
      replaceId: 42,
      timeoutMs: 1234,
      urgency: "critical"
    })
    const entry = probe.entryOf(id)
    probe.kv("exec.type", typeof id)
    probe.kv("exec.mapped", JSON.stringify({
      summary: entry.snapshot.summary,
      body: entry.snapshot.body,
      appName: entry.snapshot.appName,
      urgency: entry.snapshot.urgency,
      expireTimeout: entry.snapshot.expireTimeout,
      slot: Number(entry.notif.slot)
    }))
    probe.kv("exec.critical", entry.persistent + "," + entry.deadlineMs)

    probe.wipe()
    const s1 = Exec.notifyStatus("Status one", "line one")
    const s2 = Exec.notifyStatus("Status two", "line two")
    probe.kv("exec.status", (s1 === s2) + "," + probe.notifications.trackedCount + "," + Number(probe.entryOf(s2).notif.slot) + "," + probe.entryOf(s2).snapshot.expireTimeout + "," + probe.entryOf(s2).snapshot.summary)
    probe.kv("exec.empty", Exec.notify("", ""))
    const z1 = Exec.notify("z1", "", { replaceId: 0 })
    const z2 = Exec.notify("z2", "", { replaceId: 0 })
    probe.kv("exec.zero-replace", z1 !== z2)
    const plain = Exec.notify("plain")
    probe.kv("exec.plain", typeof plain + "," + probe.entryOf(plain).snapshot.summary + "," + probe.entryOf(plain).snapshot.body + "," + probe.entryOf(plain).snapshot.appName)
  }

  function phaseDeadlines() {
    probe.wipe()
    probe.shortId = probe.notifications.send({ summary: "short", timeoutMs: 40 })
    probe.hintId = probe.notifications.send({ summary: "hint", hints: { "x-vb-timeout": 40 } })
    probe.pinId = probe.notifications.send({ summary: "pin", timeoutMs: 0 })
    probe.critId = probe.notifications.send({ summary: "crit", urgency: "critical", timeoutMs: 40 })
    probe.defId = probe.notifications.send({ summary: "def" })
    probe.kv("deadline.armed", probe.entryOf(probe.shortId).deadlineMs + ","
      + probe.entryOf(probe.hintId).deadlineMs + ","
      + probe.entryOf(probe.pinId).deadlineMs + ","
      + probe.entryOf(probe.critId).deadlineMs + ","
      + probe.entryOf(probe.defId).deadlineMs)
    probe.kv("deadline.persistent", probe.entryOf(probe.pinId).persistent + ","
      + probe.entryOf(probe.critId).persistent + ","
      + probe.entryOf(probe.shortId).persistent)
  }

  function finishDeadlines() {
    const all = probe.notifications._tracked.slice()
    for (let i = 0; i < all.length; i++) probe.notifications.noteExitDone(all[i])
    probe.kv("deadline.expired", (probe.entryOf(probe.shortId) === null) + "," + (probe.entryOf(probe.hintId) === null))
    probe.kv("deadline.kept", (probe.entryOf(probe.pinId) !== null) + "," + (probe.entryOf(probe.critId) !== null) + "," + (probe.entryOf(probe.defId) !== null))
    const shortRow = probe.notifications.history.filter(function (r) { return r.id === probe.shortId })[0]
    const hintRow = probe.notifications.history.filter(function (r) { return r.id === probe.hintId })[0]
    probe.kv("deadline.reason", shortRow ? shortRow.closedReason : "missing")
    probe.kv("deadline.hint-reason", hintRow ? hintRow.closedReason : "missing")
  }

  Component.onCompleted: {
    try {
      phaseDefaults()
      phaseSendBasics()
      phaseReplace()
      phaseTimeoutCoercion()
      phaseHints()
      phaseTags()
      phaseDnd()
      phaseBounds()
      phaseActions()
      phaseExec()
    } catch (e) {
      probe.phaseError = "" + (e && e.message ? e.message : e)
    }
    try {
      phaseDeadlines()
    } catch (e) {
      if (probe.phaseError === "") probe.phaseError = "" + (e && e.message ? e.message : e)
    }
    checkTimer.start()
  }

  Timer {
    id: checkTimer
    interval: 180
    repeat: false
    onTriggered: {
      try {
        finishDeadlines()
      } catch (e) {
        if (probe.phaseError === "") probe.phaseError = "" + (e && e.message ? e.message : e)
      }
      probe.kv("probe.error", probe.phaseError)
      console.log("##DONE##")
    }
  }
}
