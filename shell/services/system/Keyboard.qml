pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQml
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.common

// Authoritative Hyprland keyboard state: the caps lock flag and the active
// layout, queried from the compositor request socket whenever a consumer
// needs ground truth (dialog opening, session locking, boot). Between syncs
// the values drift only by keys pressed on our own surfaces; the next sync
// re-anchors to reality either way.
//
// One writer per published value. capsOn/layout/layoutCount/layoutCode are
// derived views: the socket snapshot is one fact, local presses are a delta
// folded into the next snapshot, and a layout fact is stamped so a reply
// captured before an activelayout event cannot overwrite the newer event.
//
// layoutCode is read from the configured layout list at the active index of
// the MAIN keyboard ("us,es,ru" + 1 -> "es"), not reduced from active_keymap
// ("Spanish" -> "sp" is not a country code). Virtual keyboards are pinned to
// the first layout, so reading the first entry of j/devices would freeze the
// indicator. activelayout carries only the description, so that event also
// asks the socket for a fresh snapshot to refresh the code. The layout fact
// also carries the active index and the step that produced it, so consumers
// can animate next and prev in opposite directions.
//
// Keyboard state comes from the hyprland request socket (j/devices);
// SplitParser hands back lines, so the reply is buffered until it parses.
Singleton {
  id: root

  readonly property string tag: "keyboard"

  // Emitted after each published fact. Consumers that animate a switch take
  // this argument rather than reading the derived views, which may not have
  // re-evaluated yet inside the signal handler.
  signal layoutPublished(var fact)

  // Writer-owned facts: feedDevices writes the caps fact and (through
  // _publishLayout) the layout fact; toggleCaps writes only the delta.
  property int pendingCapsDelta: 0
  property var _capsFact: ({ caps: false, folded: 0 })
  property var _layoutFact: ({ value: "", code: "", count: 0, index: -1, step: 0, gen: -1 })
  property int _layoutGen: -1
  property int _syncLayoutGen: -1

  // Published views. CapsLock is the snapshot flag with the local presses
  // not yet folded into it applied; the layout description, its configured
  // code and its count share one fact.
  readonly property bool capsOn: root._capsFact.caps !== ((root.pendingCapsDelta - root._capsFact.folded) % 2 !== 0)
  readonly property string layout: root._layoutFact.value
  readonly property string layoutCode: root._layoutFact.code
  readonly property int layoutCount: root._layoutFact.count

  // Reply buffer for the in-flight j/devices request.
  property string deviceBuf: ""

  Component.onCompleted: {
    Registry.register(root.tag, root)
    root.sync()
  }

  Component.onDestruction: Registry.unregister(root.tag)

  function sync() {
    if (Hyprland.requestSocketPath === "") return
    root.deviceBuf = ""
    // A reply belongs to the layout generation current when it was asked.
    // An activelayout event since then has already published newer truth.
    root._syncLayoutGen = root._layoutGen
    // Assigning true to an already-connected socket changes nothing, so no
    // fresh j/devices goes out and a reply still in flight from before this
    // sync would be taken as the answer. Drop the connection first so the
    // reconnect always asks again.
    if (devicesSocket.connected) devicesSocket.connected = false
    devicesSocket.connected = true
  }

  // The one writer of the layout fact. An event carries neither a code nor a
  // count, so an omitted field keeps the one read with the last snapshot. A
  // step of +1 is a next, -1 a prev; 0 means the index is unknown or the
  // change is too large to name.
  function _publishLayout(value, code, count, index, step) {
    const prev = root._layoutFact
    root._layoutFact = {
      value: String(value ?? ""),
      code: code === undefined ? prev.code : String(code ?? ""),
      count: count === undefined ? prev.count : count,
      index: index === undefined ? prev.index : index,
      step: step === undefined ? 0 : step,
      gen: ++root._layoutGen
    }
    root.layoutPublished(root._layoutFact)
  }

  // One wrap-aware step from the old index to the new. Synchronized layouts
  // can wrap (next from the last index, prev from the first), so a raw index
  // delta alone would report the wrong direction at either end.
  function _layoutStep(prev, next, count) {
    if (!(prev >= 0) || !(next >= 0) || !(count > 0) || prev === next) return 0
    const forward = (next - prev + count) % count
    if (forward === 1) return 1
    if (forward === count - 1) return -1
    return 0
  }

  // Key-level delta reported by focused surfaces between authoritative
  // syncs; CapsLock key events carry no absolute state on Wayland, so the
  // view applies the unfolded parity to the last snapshot.
  function toggleCaps() {
    root.pendingCapsDelta = root.pendingCapsDelta + 1
  }

  function feedDevices(line) {
    root.deviceBuf += line + "\n"
    // A j/devices reply is one JSON document across many parser lines, and the
    // only completion signal is a parse that succeeds. Attempting it per line
    // re-parsed the growing prefix once per line (quadratic in the reply), so
    // the attempt is gated on the buffer's last non-space byte closing the
    // document. Inner lines end on a key, a comma or an opener, never on a
    // closer.
    const trimmed = root.deviceBuf.replace(/\s+$/, "")
    if (trimmed === "") return
    const last = trimmed.charAt(trimmed.length - 1)
    if (last !== "}" && last !== "]") return
    let data
    try {
      data = JSON.parse(trimmed)
    } catch (e) {
      return // reply still incomplete
    }
    root.deviceBuf = ""
    devicesSocket.connected = false
    const kbs = data.keyboards ?? []
    if (kbs.length === 0) return
    let caps = false
    for (const kb of kbs) caps = caps || kb.capsLock === true
    // Fold the presses since the last snapshot into this one so a reply
    // captured before a press cannot undo it; record how many were folded
    // so a later snapshot does not apply the same press twice.
    const delta = (root.pendingCapsDelta - root._capsFact.folded) % 2 !== 0
    root._capsFact = { caps: caps !== delta, folded: root.pendingCapsDelta }
    if (root._layoutGen === root._syncLayoutGen) {
      // switchxkblayout changes the main keyboard only; the virtual keyboards
      // that precede it in j/devices stay on the first layout forever.
      const kb = kbs.find(device => device.main === true) ?? kbs[0]
      const keymap = kb.active_keymap ?? ""
      const layouts = String(kb.layout ?? "").split(",").filter(part => part.trim() !== "")
      const index = Number(kb.active_layout_index)
      const active = Number.isInteger(index) && index >= 0 && index < layouts.length ? layouts[index] : ""
      // The layout token can carry a variant ("es(nodeadkeys)"); the country
      // code is the part before it. Older compositors omit the index, in which
      // case consumers fall back to their description-derived code.
      const code = active.split(/[(:]/)[0].trim().toLowerCase()
      root._publishLayout(keymap, code, layouts.length,
        Number.isInteger(index) ? index : -1,
        root._layoutStep(root._layoutFact.index, index, layouts.length))
    }
  }

  Socket {
    id: devicesSocket

    path: Hyprland.requestSocketPath
    parser: SplitParser {
      onRead: message => root.feedDevices(message)
    }

    onConnectedChanged: {
      if (!connected) return
      devicesSocket.write("j/devices")
      devicesSocket.flush()
    }
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      // A config reload can add or drop layouts (input:kb_layout) without
      // switching the active one, so no activelayout follows it and the
      // layout count would stay stale until the next switch.
      if (event.name === "configreloaded") {
        root.sync()
        return
      }
      if (event.name !== "activelayout") return
      const sep = event.data.indexOf(",")
      if (sep !== -1) root._publishLayout(event.data.slice(sep + 1))
      // The event names only the keymap description; the authoritative code
      // lives in j/devices, so ask the socket for a fresh snapshot.
      root.sync()
    }
  }
}
