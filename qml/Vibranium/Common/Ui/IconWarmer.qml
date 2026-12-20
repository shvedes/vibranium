pragma ComponentBehavior: Bound

import QtQuick
import QtQml.Models
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Decodes themed icon rasters ahead of first paint, using MediaArt's warmer
// idiom: hidden `cache: true` Images push each (source, sourceSize) pair into
// Qt's shared decoded-image cache, so a consumer Icon asking for the same pair
// is Image.Ready in the frame it is created instead of showing an empty slot
// for the duration of the async SVG decode.
//
// Qt's decoded-image cache is keyed on both the source string and sourceSize
// (measured on this build). VbContext.icons.url fixes the source; Icon.qml sets its
// sourceSize to the logical canvas times the containing window's DPR. So
// `side` must match the consumer's Icon size token (menu rows use
// Ui.rowIconW) and the DPR below is read from this item's own window, which
// for the menu warmer is the persistent panel window. A mismatch in either
// field decodes a second raster and the new delegate still blanks for a frame.
//
// Requests are deduplicated by (name, colorKey, accentKey) and capped. Theme
// changes need no handler: VbContext.icons.url reads Theme.color, so every warmer's
// source binding re-evaluates onto the new palette's URLs on its own.
Item {
  id: root

  // Logical side of the consuming Icon. Menu rows render at Ui.rowIconW.
  property real side: Ui.rowIconW
  property real fallbackDevicePixelRatio: 1
  // Bound on live warmers, independent of Icons' recolor-string cache.
  readonly property int capacity: 256
  readonly property int size: warms.count
  readonly property int refused: root._refused

  // Exact sourceSize an Icon of `side` builds in this window (Icon.qml:188).
  readonly property real _dpr: {
    const w = Window.window
    const d = w ? w.devicePixelRatio : 0
    return typeof d === "number" && isFinite(d) && d > 0 ? d : root.fallbackDevicePixelRatio
  }
  readonly property size rasterSize: Qt.size(root.side * root._dpr, root.side * root._dpr)

  property var _entries: ({})
  property int _refused: 0

  function _key(req) {
    return String(req.name) + "\u0000" + String(req.colorKey) + "\u0000" + String(req.accentKey)
  }

  function _url(req) {
    return VbContext.iconUrl(String(req.name), String(req.colorKey), String(req.accentKey),
      "", 0, root.side * root._dpr)
  }

  // Add requests to the warm set without dropping earlier ones: Menu warms
  // more than one bundle, and each call must leave the previous glyphs alone.
  // Appends to the live ListModel instead of reassigning an array, so the
  // Repeater creates only this call's new Images. A fresh array per call made
  // every batch rebuild the whole warm set (O(n^2) delegate churn during the
  // boot warm, and a frame stall every few batches).
  function warm(list) {
    const src = Array.isArray(list) ? list : []
    const fresh = []
    for (let i = 0; i < src.length; i++) {
      const raw = src[i]
      const name = typeof raw === "string"
        ? raw : String(raw && raw.name ? raw.name : "")
      if (name === "") continue
      const req = typeof raw === "string"
        ? { name: name, colorKey: "foreground_0", accentKey: "" }
        : {
          name: name,
          colorKey: String(raw.colorKey ?? "foreground_0"),
          accentKey: String(raw.accentKey ?? "")
        }
      const key = root._key(req)
      if (root._entries[key] === true) continue
      if (warms.count + fresh.length >= root.capacity) {
        root._refused++
        continue
      }
      root._entries[key] = true
      fresh.push(req)
    }
    if (fresh.length > 0) warms.append(fresh)
  }

  // Warmers are observable for the probe and for diagnostics: one live Image
  // per admitted request, in the same order as the warm set.
  function warmerAt(index) { return rep.itemAt(index) }
  function urlAt(index) {
    if (index < 0 || index >= warms.count) return ""
    const req = warms.get(index)
    return req ? root._url(req) : ""
  }

  ListModel { id: warms }

  Repeater {
    id: rep

    // An URL cannot be produced before the boot scan publishes _raw; an empty
    // model would only make an Image idle until the scan lands.
    model: VbContext.icons.ready ? warms : 0

    Image {
      required property string name
      required property string colorKey
      required property string accentKey

      visible: false
      asynchronous: true
      cache: true
      sourceSize: root.rasterSize
      source: root._url({ name: name, colorKey: colorKey, accentKey: accentKey })
    }
  }
}
