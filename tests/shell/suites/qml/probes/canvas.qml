// Probe: the complete Canvas QML surface, built headlessly.
//
// This probe does not read source. It constructs the real CanvasWindow, the
// standalone CanvasSurface/StylePanel/Toolbar/Minimap/CropDialog types, drives
// their functions across a real event loop, and reads the resulting document,
// selection, derived style and UI geometry back. The companion driver owns the
// expected values.
//
// The window is hidden because CanvasApp is not shown, so this cannot open a
// user-visible surface. It is still the production window tree: its top bar,
// tab strip, menu, surface and inspector are the same objects the app uses.

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.apps.canvas
import "features/apps/canvas/CanvasModel.js" as Model
import "common/image/CanvasTheme.js" as Theme

Item {
  id: probe
  width: 900
  height: 700

  CanvasWindow { id: win }
  CanvasSurface { id: surface; host: win; width: 400; height: 300 }
  CanvasStylePanel { id: panel; host: win; width: 276; height: 900 }
  CanvasToolbar { id: toolbar; tool: win.tool; geo: win.geo; activeGeo: win.selectedGeo; zoom: win.zoom; sticky: win.toolLocked }
  CanvasMinimap { id: minimap; host: win; revision: win.revision; pageId: win.pageId; camX: win.camX; camY: win.camY; zoom: win.zoom; viewW: 400; viewH: 300 }
  CanvasCropDialog { id: crop; host: win; width: 900; height: 700 }
  CanvasController { id: controller }

  property string failure: ""
  property int hoverHandlersFound: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function fail(where, error) {
    if (probe.failure === "") probe.failure = where + ": " + (error && error.message ? error.message : error)
  }

  function named(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const found = probe.named(kids[i], name)
      if (found !== null) return found
    }
    const resources = item.resources || []
    for (let i = 0; i < resources.length; i++) {
      const found = probe.named(resources[i], name)
      if (found !== null) return found
    }
    return null
  }

  function allNamed(item, name, out) {
    const list = out || []
    if (item === null || item === undefined) return list
    if (item.objectName === name) list.push(item)
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) probe.allNamed(kids[i], name, list)
    return list
  }

  function resetDocument() {
    win.themeMode = "light"
    win.defaults = {
      color: "black", fill: "none", dash: "solid", size: "m",
      font: "draw", opacity: 1, textAlign: "start",
      align: "middle", valign: "middle"
    }
    win.activeTab.doc = Model.newDrawing()
    win.activeTab.path = ""
    win.activeTab.diskText = null
    win.activeTab.dirty = false
    win.activeTab.selection = []
    win.activeTab.undo = []
    win.activeTab.redo = []
    win.activeTab.editBase = null
    win.activeTab.savedText = ""
    win.revision++
    win.styleRevision++
    win.grid = false
    win.minimap = false
    win.toolLocked = false
    win.focusMode = false
    win.setGeo("rectangle")
    win.setTool("select")
    win.setViewSize(400, 300)
    win.setCamera(0, 0, 1)
  }

  function add(type, options) {
    const opts = Object.assign({ page: win.pageId, parent: win.pageId }, options || {})
    const s = Model.addShape(win.doc, type, opts)
    win.revision++
    win.styleRevision++
    return s
  }

  function syncPanel() {
    panel.styleRevision = win.styleRevision
  }

  function key(keyCode, text, modifiers) {
    const event = { key: keyCode, text: text || "", modifiers: modifiers || 0, accepted: false }
    win.keyPressed(event)
    return event.accepted
  }

  function runFacade() {
    kv("app.tag", CanvasApp.tag)
    kv("app.ready", CanvasApp.facadeReady)
    kv("app.visible", CanvasApp.visible)
    const status = JSON.parse(CanvasApp.status())
    kv("app.status.visible", status.visible)
    kv("app.status.controller", status.controller)
    const bad = CanvasApp.openPath("relative/path.canvas")
    kv("app.open.relativeError", bad.error)
    kv("app.asPath.absolute", CanvasApp._asPath("/tmp/a.canvas"))
    kv("app.asPath.file", CanvasApp._asPath("file:///tmp/a%20b.canvas"))
    kv("app.asPath.relative", CanvasApp._asPath("relative.canvas"))
    kv("app.close.hidden", CanvasApp.close())
    kv("app.registry", Registry.registeredIds().indexOf("canvas") !== -1)
    kv("app.registered.tag", Registry.get("canvas", "tag"))
    kv("app.registry.call", Registry.call("canvas", "status") !== null)
    kv("controller.window.idle", controller.window === null)
    kv("app.asPath.localhost", CanvasApp._asPath("file://localhost/tmp/a.canvas"))
    kv("app.asPath.remote", CanvasApp._asPath("file://localhost.example/tmp/a.canvas"))
    kv("app.asPath.relativeUrl", CanvasApp._asPath("file:relative.canvas"))
    kv("app.asPath.literalPercent", CanvasApp._asPath("/tmp/a%20b.canvas"))
    kv("app.new.accepted", CanvasApp.newDocument())
    kv("app.open.replaced", CanvasApp.openPath("/tmp/plan.canvas").state)
    kv("app.request.latest", CanvasApp.takeRequest()?.kind)
    CanvasApp.newDocument()
    kv("app.close.loading", CanvasApp.close())
    kv("app.request.retired", CanvasApp.takeRequest() === null)
  }

  function runWindowContract() {
    win.defaults = {
      color: "black", fill: "none", dash: "solid", size: "m",
      font: "draw", opacity: 1, textAlign: "start",
      align: "middle", valign: "middle"
    }
    win.grid = false
    win.minimap = false
    win.toolLocked = false
    kv("win.tabs", win.tabs.length)
    kv("win.active", win.activeTabId !== "")
    kv("win.tab.id.prefix", win.tabs.length > 0 && String(win.tabs[0].tabId).indexOf("tab:") === 0)
    kv("win.tab.name", win.tabs.length > 0 ? win.tabs[0].name : "")
    kv("win.window.visible", win.window.visible)
    kv("win.window.title", win.window.title)
    kv("win.window.width", win.window.width)
    kv("win.window.height", win.window.height)
    kv("win.default.color", win.defaults.color)
    kv("win.default.opacity", win.defaults.opacity)
    kv("win.page.id", win.pageId !== "")
    kv("win.shortcuts.enabled", win.shortcutsEnabled)
    kv("win.styleDock.width", win.styleDockWidth)
    kv("win.hasContent.empty", win.hasContent)
    resetDocument()
    const geo = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    win.select([geo.id])
    kv("win.hasContent.one", win.hasContent)
    kv("win.snapshot.kind", win.styleSnapshot().kind)
    kv("win.primary.id", win.primaryShape() !== null ? win.primaryShape().id : "")
    kv("win.visibleShapes", win.visibleShapes().length)
    MotionPolicy.debugForceOn = true
    win.fitTo({ x: 0, y: 0, w: 200, h: 100 })
    kv("fit.running", win.cameraAnim.running)
    kv("fit.animating", win._cameraMove !== null)
    MotionPolicy.debugDisabled = true
    MotionPolicy.debugForceOn = false
    kv("fit.finishesWhenDisabled", win._cameraMove === null && win.camX === 100
      && win.camY === 50 && !win.cameraAnim.running)
    MotionPolicy.debugDisabled = false
    win.setCamera(0, 0, 1)
  }

  function runEditing() {
    resetDocument()
    const a = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    const b = add("geo", { x: 200, y: 0, w: 50, h: 50 })
    win.select([a.id])
    kv("select.one", win.selection.length)
    win.applyStyle("color", "red")
    kv("style.applied", win.doc.shapes[a.id].color)
    kv("style.default", win.defaults.color)
    win.applyStyle("opacity", 0.55)
    kv("style.opacity", win.doc.shapes[a.id].opacity)
    win.undo()
    kv("undo.color", win.doc.shapes[a.id].color)
    kv("undo.opacity", win.doc.shapes[a.id].opacity)
    win.redo()
    kv("redo.opacity", win.doc.shapes[a.id].opacity)

    resetDocument()
    const ga = add("geo", { x: 0, y: 0, w: 50, h: 50 })
    const gb = add("geo", { x: 100, y: 0, w: 50, h: 50 })
    win.select([ga.id, gb.id])
    win.applyAction("group")
    kv("group.selection", win.selection.length)
    kv("group.type", win.primaryShape() !== null ? win.primaryShape().type : "")
    win.applyAction("ungroup")
    kv("ungroup.selection", win.selection.length)
    kv("ungroup.type", win.primaryShape() !== null ? win.primaryShape().type : "")
    win.select([ga.id])
    win.applyAction("lock")
    kv("lock.value", win.doc.shapes[ga.id].locked)
    kv("lock.selection", win.selection.length)
    win.select([ga.id])
    kv("lock.cannotSelect", win.selection.length)
    const unlockAction = win.contextActions().filter(a => a.id === "unlockAll")[0]
    kv("lock.unlockEnabled", unlockAction !== undefined && unlockAction.enabled)
    win.applyAction("unlockAll")
    kv("lock.unlocked", win.doc.shapes[ga.id].locked === false)
    const afterUnlock = win.contextActions().filter(a => a.id === "unlockAll")[0]
    kv("lock.unlockDisabledAfter", afterUnlock !== undefined && afterUnlock.enabled === false)
    win.select([gb.id])
    win.applyAction("front")
    kv("front.index", win.doc.shapes[gb.id].index > win.doc.shapes[ga.id].index)
    win.applyAction("back")
    kv("back.index", win.doc.shapes[gb.id].index < win.doc.shapes[ga.id].index)

    resetDocument()
    const copy = add("geo", { x: 10, y: 10, w: 20, h: 20 })
    win.select([copy.id])
    const made = win.duplicateSelection()
    kv("duplicate.count", made.length)
    kv("duplicate.selection", win.selection.length)
    kv("duplicate.offset", win.doc.shapes[made[0]].x === 28 && win.doc.shapes[made[0]].y === 28)
    win.nudge(5, -5)
    kv("nudge.position", win.doc.shapes[made[0]].x + "," + win.doc.shapes[made[0]].y)
    win.doc.shapes[made[0]].rotation = 1
    win.doc.shapes[made[0]].flipX = true
    win.resetRotation()
    kv("reset.rotation", win.doc.shapes[made[0]].rotation)
    win.resetStyle()
    kv("reset.flip", win.doc.shapes[made[0]].flipX)
    win.removeSelection()
    kv("delete.removed", Model.shapeById(win.doc, made[0]) === null)

    resetDocument()
    const copied = add("geo", { x: 10, y: 10, w: 20, h: 20 })
    win.select([copied.id])
    kv("copy.selected", win.copySelection())
    kv("copy.clipboard", win._clipboard !== null)
    kv("paste.result", win._pasteClip(win._clipboard))
    const pasted = win.primaryShape()
    kv("paste.selection", win.selection.length)
    kv("paste.offset", pasted !== null ? pasted.x + "," + pasted.y : "")

    resetDocument()
    kv("export.empty", win.beginExport("png", false))
    add("image", { x: 0, y: 0, w: 40, h: 40 })
    kv("export.imageSvg", win.beginExport("svg", false))

    resetDocument()
    const selectedGeo = add("geo", { x: 0, y: 0, w: 30, h: 30 })
    win.select([selectedGeo.id])
    kv("toolbar.selectedGeo", win.selectedGeo)
    kv("toolbar.activeGeo", toolbar.activeGeo)
    win.setTool("hand")
    kv("tool.selectionAfterHand", win.selection.length)
    win.setTool("select")

    resetDocument()
    const exportImage = add("image", { x: 0, y: 0, w: 20, h: 20 })
    win.doc.assets.exportPicture = {
      id: "exportPicture", type: "image", name: "p.png", mime: "image/png",
      src: "file:///p.png", w: 20, h: 20
    }
    exportImage.assetId = "exportPicture"
    win.select([exportImage.id])
    win.exportIds = [exportImage.id]
    kv("export.imageSources", win._exportImageSources().length)
    win.exportIds = []

    resetDocument()
    add("geo", { x: 0, y: 0, w: 10, h: 10 })
    add("geo", { x: 20, y: 0, w: 10, h: 10 })
    win.clearAll()
    kv("clear.shapes", win.visibleShapes().length)
    kv("clear.selection", win.selection.length)
    win.undo()
    kv("clear.undo", win.visibleShapes().length)
  }

  function runKeyboard() {
    resetDocument()
    kv("key.geo", key(Qt.Key_G, "g", 0))
    kv("key.tool.geo", win.tool)
    kv("key.sticky", key(Qt.Key_Q, "q", 0))
    kv("key.locked", win.toolLocked)
    win.setTool("select")
    const s = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    win.select([s.id])
    kv("key.delete", key(Qt.Key_Delete, "", 0))
    kv("key.removed", win.visibleShapes().length)
    const t = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    win.select([t.id])
    key(Qt.Key_Right, "", 0)
    kv("key.nudge", win.doc.shapes[t.id].x)
    key(Qt.Key_Right, "", Qt.ShiftModifier)
    kv("key.nudge.shift", win.doc.shapes[t.id].x)
    win.activeTab.selection = []
    const beforeCam = win.camX
    key(Qt.Key_Right, "", 0)
    kv("key.pan", win.camX !== beforeCam)
    key(Qt.Key_Escape, "", 0)
    kv("key.escape", win.selection.length)
  }

  function runContext() {
    resetDocument()
    const s = add("text", { x: 0, y: 0, w: 40, h: 20, text: "hello", autoSize: true })
    win.select([s.id])
    const actions = win.contextActions()
    kv("context.count", actions.length)
    kv("context.edit", actions.filter(a => a.id === "edit")[0].enabled)
    kv("context.duplicate", actions.filter(a => a.id === "duplicate")[0].enabled)
    kv("context.group", actions.filter(a => a.id === "group")[0].enabled)
    kv("context.ungroup", actions.filter(a => a.id === "ungroup")[0].enabled)
    kv("context.crop", actions.filter(a => a.id === "crop")[0].enabled)
    kv("context.resetRotation", actions.filter(a => a.id === "resetRotation")[0].enabled)
    win.activeTab.selection = []
    const empty = win.contextActions()
    kv("context.emptyEdit", empty.filter(a => a.id === "edit")[0].enabled)
    kv("context.emptyPaste", empty.filter(a => a.id === "paste")[0].enabled)
    win.requestContextMenu(10, 10, { x: 0, y: 0 })
    kv("context.open", win.contextOpen)
    win.runContext("duplicate")
    kv("context.closed", win.contextOpen === false)
  }

  function runTabs() {
    resetDocument()
    const first = win.tabs.length > 0 ? win.tabs[0] : null
    win.newTab()
    kv("tab.afterNew", win.tabs.length)
    kv("tab.newActive", win.activeTabId !== first.tabId)
    kv("tab.newName", win._activeTabLabel())
    const second = win._tabById(win.activeTabId)
    const inSecond = add("geo", { x: 10, y: 10, w: 10, h: 10 })
    win.select([inSecond.id])
    win.setCamera(10, 20, 2)
    win._activateTab(first.tabId)
    kv("tab.backActive", win.activeTabId === first.tabId)
    kv("tab.firstShapes", win.visibleShapes().length)
    const inFirst = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    win.select([inFirst.id])
    win._activateTab(second.tabId)
    kv("tab.secondShapes", win.visibleShapes().length)
    kv("tab.secondSelection", win.selection.length)
    kv("tab.secondCamera", win._zoomTarget)
    win.closeTabAt(second.tabId)
    kv("tab.closeInactive", win.tabs.length)
    kv("tab.closeActive", win.activeTabId === first.tabId)
    win.newTab()
    win.activeTab.dirty = true
    kv("tab.dirtyClose", win.closeTab())
    kv("tab.prompt", win.promptOpen)
    kv("tab.dirtyCount", win.tabs.length)
    win.resolvePrompt("cancel")
    kv("tab.cancelCount", win.tabs.length)
    win.activeTab.dirty = true
    win.closeTab()
    win.resolvePrompt("discard")
    kv("tab.discardCount", win.tabs.length)
    resetDocument()
    win.newDocument()
    kv("tab.pristineNew", win.tabs.length)
    add("geo", { x: 0, y: 0, w: 10, h: 10 })
    win.activeTab.dirty = true
    win.newDocument()
    kv("tab.dirtyNew", win.tabs.length)
    kv("tab.windowCloseNeedsPrompt", win.requestClose() === false && win.promptOpen)
    kv("tab.windowCloseTargetsDirty", win.activeTabId === first.tabId)
    win.resolvePrompt("cancel")
    kv("tab.windowCloseCancelKeepsTabs", win.tabs.length === 2)
    kv("tab.nameSecond", win._nextUntitledName())
    kv("tab.filename", win._filename("/tmp/a.canvas"))
  }

  function runSurface() {
    resetDocument()
    win.setTool("select")
    win.setViewSize(400, 300)
    win.setCamera(0, 0, 1)
    win.setTool("geo")
    win.setGeo("rectangle")
    surface.width = 400
    surface.height = 300
    surface.press(200, 150, Qt.LeftButton, 0)
    kv("surface.draft", win.visibleShapes().length)
    surface.move(300, 250, 0)
    surface.release(300, 250, 0)
    const made = win.visibleShapes()[0]
    kv("surface.created", made !== undefined)
    kv("surface.selected", win.selection.length)
    kv("surface.geometry", made !== undefined ? made.x + "," + made.y + "," + made.w + "," + made.h : "")
    kv("surface.handles", surface.handlePositions().length)
    win.applyStyle("color", "red")
    kv("surface.liveColor", made !== undefined ? made.color : "")
    win.applyStyle("opacity", 0.55)
    kv("surface.liveOpacity", made !== undefined ? made.opacity : "")
    win.setTool("select")
    surface.press(250, 200, Qt.LeftButton, 0)
    kv("surface.moveMode", surface._modeName)
    kv("surface.moveMarquee", surface._marquee === null)
    surface.move(260, 210, 0)
    const moved = made !== undefined ? Model.shapeById(win.doc, made.id) : null
    kv("surface.moveGeometry", moved !== null ? moved.x + "," + moved.y : "")
    surface.release(260, 210, 0)

    resetDocument()
    const back = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    const front = add("geo", { x: 20, y: 20, w: 40, h: 40 })
    win.select([back.id])
    surface.press(230, 180, Qt.LeftButton, 0)
    surface.release(230, 180, 0)
    kv("hit.foreground", win.selection[0] === front.id)
    surface.press(290, 240, Qt.LeftButton, 0)
    surface.release(290, 240, 0)
    kv("hit.background", win.selection[0] === back.id)

    // The selected back shape's east handle lies inside the foreground shape.
    // A handle must not steal that press: the foreground object is the click
    // target even though a handle is under the pointer.
    resetDocument()
    const handleBack = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    const handleFront = add("geo", { x: 80, y: 0, w: 60, h: 60 })
    win.select([handleBack.id])
    surface.press(300, 200, Qt.LeftButton, 0)
    surface.release(300, 200, 0)
    kv("hit.handleOverForeground", win.selection[0] === handleFront.id)

    // A handle over a shape *behind* the selection still belongs to the
    // selection. Only a foreground object may veto it.
    resetDocument()
    const behindLine = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    const lineOnTop = add("line", {
      x: 0, y: 0, w: 100, h: 100,
      linePoints: [
        { id: "p1", index: 0, x: 0, y: 0 },
        { id: "p2", index: 1, x: 100, y: 100 }
      ]
    })
    win.select([lineOnTop.id])
    surface.press(250, 150, Qt.LeftButton, 0)
    kv("hit.handleOverBackground", surface._modeName === "resize"
      && win.selection[0] === lineOnTop.id)
    surface.release(250, 150, 0)

    // A selected child inside a frame answers for its own area, not only for
    // the frame's box. The frame's bounds contain the point, but the object
    // under the pointer is the child and must move from anywhere in its box.
    resetDocument()
    const frame = add("frame", { x: 0, y: 0, w: 100, h: 100 })
    const frameChild = add("line", {
      parent: frame.id,
      x: 0, y: 0, w: 100, h: 100,
      linePoints: [
        { id: "p1", index: 0, x: 0, y: 0 },
        { id: "p2", index: 1, x: 0, y: 100 },
        { id: "p3", index: 2, x: 100, y: 100 }
      ]
    })
    win.select([frameChild.id])
    surface.press(250, 200, Qt.LeftButton, 0)
    kv("hit.childArea", surface._modeName === "move" && win.selection[0] === frameChild.id)
    surface.release(250, 200, 0)

    resetDocument()
    win.setTool("select")
    const text = add("text", { x: 0, y: 0, w: 100, h: 40, text: "Hello", autoSize: true })
    win.select([text.id])
    surface.press(300, 190, Qt.LeftButton, 0)
    surface.move(500, 390, 0)
    surface.release(500, 390, 0)
    const grown = Model.shapeById(win.doc, text.id)
    const metrics = surface._textMetrics(grown.text, grown, Model.textFontSize(grown))
    kv("text.fontScale", grown.fontScale)
    kv("text.auto", grown.autoSize)
    kv("text.hugsWidth", Math.abs(grown.w - (metrics.width + 2)) < 0.01)
    kv("text.hugsHeight", Math.abs(grown.h - metrics.height) < 0.01)

    resetDocument()
    win.setTool("select")
    const t1 = add("text", { x: 0, y: 0, w: 60, h: 30, text: "one", autoSize: true })
    const t2 = add("text", { x: 100, y: 0, w: 60, h: 30, text: "two", autoSize: true })
    win.select([t1.id, t2.id])
    const b = Model.selectionBounds(win.doc, win.selection)
    surface.press(200 + b.w, 150 + b.h, Qt.LeftButton, 0)
    surface.move(500, 390, 0)
    surface.release(500, 390, 0)
    const grown1 = Model.shapeById(win.doc, t1.id)
    const grown2 = Model.shapeById(win.doc, t2.id)
    kv("text.multiFirst", grown1.fontScale > 1)
    kv("text.multiSecond", grown2.fontScale > 1)

    resetDocument()
    win.setTool("select")
    const shrunk = add("text", { x: 0, y: 0, w: 100, h: 40, text: "A long line of text", autoSize: true })
    win.select([shrunk.id])
    surface.press(300, 190, Qt.LeftButton, 0)
    surface.move(202, 152, 0)
    surface.release(202, 152, 0)
    const small = Model.shapeById(win.doc, shrunk.id)
    const smallMetrics = surface._textMetrics(small.text, small, Model.textFontSize(small))
    kv("text.shrinkAuto", small.autoSize)
    kv("text.shrinkScale", small.fontScale)
    kv("text.shrinkHugsWidth", Math.abs(small.w - (smallMetrics.width + 2)) < 0.01)
    kv("text.shrinkHugsHeight", Math.abs(small.h - smallMetrics.height) < 0.01)

    resetDocument()
    win.setTool("select")
    const panned = add("geo", { x: -200, y: -200, w: 20, h: 20 })
    win.select([panned.id])
    win.setCamera(0, 0, 1)
    surface.press(200, 150, Qt.LeftButton, 0)
    kv("surface.emptyDragMode", surface._modeName)
    surface.move(240, 170, 0)
    kv("surface.emptyDragCamera", win.camX !== 0 || win.camY !== 0)
    surface.release(240, 170, 0)
    kv("surface.emptyDragSelection", win.selection.length)

    resetDocument()
    const far = add("geo", { x: -200, y: -200, w: 20, h: 20 })
    win.select([far.id])
    surface.press(300, 220, Qt.LeftButton, 0)
    surface.release(300, 220, 0)
    kv("surface.emptyClickSelection", win.selection.length)

    resetDocument()
    win.setTool("select")
    win.setCamera(0, 0, 1)
    const titleFrame = add("frame", { x: -200, y: -50, w: 480, h: 300 })
    surface.beginTextEdit(titleFrame.id)
    const editFrame = probe.named(surface, "canvasTextEditorFrame")
    const titleEditor = probe.named(surface, "canvasTextEditor")
    const titlePoint = Model.worldToScreen(surface.currentView(), titleFrame.x, titleFrame.y)
    const titleTop = titlePoint.y - Model.frameTitleMetrics(titleFrame).top * win.zoom
    kv("frame.popupWidth", editFrame !== null ? Math.round(editFrame.width) : -1)
    kv("frame.popupHeight", editFrame !== null ? Math.round(editFrame.height) : -1)
    kv("frame.popupAlignsLeft", editFrame !== null && editFrame.x === titlePoint.x)
    kv("frame.popupAboveTitle", editFrame !== null
      && editFrame.y + editFrame.height <= titleTop)
    kv("frame.popupTitleGap", editFrame !== null
      ? Math.round(titleTop - (editFrame.y + editFrame.height)) : -1)
    kv("frame.popupCompact", editFrame !== null
      && editFrame.width < titleFrame.w * win.zoom && editFrame.height < 40)
    kv("frame.popupNoWrap", surface._editorNoWrap)
    kv("frame.popupTextColor", titleEditor !== null ? String(titleEditor.color) : "")
    kv("frame.popupChromeText", String(Ui.solid("foreground_0")))
    kv("frame.titleHit", Model.hitTest(win.doc, win.pageId,
      { x: titleFrame.x + 4, y: titleFrame.y - 8 }, 0) === titleFrame.id)
    surface.commitEditor()
  }

  function runPanel() {
    resetDocument()
    win.setTool("select")
    kv("panel.width", panel.width)
    kv("panel.noSelectionEnabled", panel.actionEnabled("duplicate"))
    const a = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    const b = add("geo", { x: 20, y: 0, w: 10, h: 10 })
    win.select([a.id, b.id])
    syncPanel()
    kv("panel.twoGroup", panel.actionEnabled("group"))
    kv("panel.twoAlign", panel.actionEnabled("align-left"))
    kv("panel.twoDistribute", panel.actionEnabled("distribute-x"))
    kv("panel.twoEdit", panel.actionEnabled("edit"))
    kv("panel.twoCrop", panel.actionEnabled("crop"))
    const c = add("geo", { x: 40, y: 0, w: 10, h: 10 })
    win.select([a.id, b.id, c.id])
    syncPanel()
    kv("panel.threeDistribute", panel.actionEnabled("distribute-x"))
    win.applyAction("group")
    syncPanel()
    kv("panel.groupUngroup", panel.actionEnabled("ungroup"))
    const image = add("image", { x: 0, y: 100, w: 50, h: 50 })
    win.select([image.id])
    syncPanel()
    kv("panel.imageCrop", panel.actionEnabled("crop"))
    kv("panel.imageEditEnabled", panel.actionEnabled("edit"))
    win.setTool("draw")
    syncPanel()
    kv("panel.toolDisabled", panel.actionEnabled("duplicate") === false)
    win.setTool("select")
    win.select([a.id])
    win.applyStyle("opacity", 0.55)
    syncPanel()
    kv("panel.opacity", panel.currentOpacity)
    kv("panel.opacityInk", panel.currentInk)
    kv("panel.opacityHex", Theme.isHex(panel.currentInk))
    panel.resetOpacity()
    kv("panel.opacityReset", win.doc.shapes[a.id].opacity)
    panel._setOpacityAt(25, 100)
    syncPanel()
    kv("panel.opacityAt", win.doc.shapes[a.id].opacity)
    panel._setOpacityAt(0, 0)
    kv("panel.badWidth", win.doc.shapes[a.id].opacity)
    const blackChecker = probe.named(panel, "canvasColorChecker_black")
    const blackFill = probe.named(panel, "canvasColorAlphaFill_black")
    kv("panel.colorCheckerVisible", blackChecker !== null && blackChecker.visible)
    kv("panel.colorFillAlpha", blackFill !== null ? Math.round(Number(blackFill.color.a) * 1000) / 1000 : -1)
    const canvasPicker = probe.named(panel, "canvasColorPicker")
    const acceptedHex = canvasPicker !== null && canvasPicker._applyCode("#00ff00")
    if (acceptedHex) panel._applyCustom()
    kv("panel.acceptHex", acceptedHex)
    syncPanel()
    kv("panel.hexColor", win.doc.shapes[a.id].color)
    kv("panel.rejectedHex", canvasPicker !== null && canvasPicker._applyCode("not-a-color") === false)
    const colorGrid = probe.named(panel, "canvasColorGrid")
    const opacityBar = probe.named(panel, "canvasOpacityBar")
    const customChecker = probe.named(panel, "canvasCustomColorChecker")
    const customFill = probe.named(panel, "canvasCustomColorFill")
    const customTile = probe.named(panel, "canvasCustomColorTile")
    const titleRule = probe.named(panel, "canvasStyleTitleRule")
    const styleTitle = probe.named(panel, "canvasStyleTitle")
    const opacityTitle = probe.named(panel, "canvasOpacityTitle")
    const opacityPercent = probe.named(panel, "canvasOpacityPercent")
    kv("panel.opacitySwatch", probe.named(panel, "canvasOpacitySwatch") !== null)
    kv("panel.opacityHeaderText", opacityTitle !== null ? opacityTitle.text : "missing")
    kv("panel.opacityPercent", opacityPercent !== null ? opacityPercent.text : "missing")
    kv("panel.opacityHeaderAboveBar", opacityTitle !== null && opacityBar !== null
      ? opacityTitle.mapToItem(panel, 0, opacityTitle.height).y <= opacityBar.mapToItem(panel, 0, 0).y : false)
    kv("panel.customTileSelected", customTile !== null ? customTile.selected : "missing")
    kv("panel.customCheckerVisible", customChecker !== null && customChecker.visible)
    kv("panel.customFillAlpha", customFill !== null ? Math.round(Number(customFill.color.a) * 1000) / 1000 : -1)
    kv("panel.opacityUnderColors", colorGrid !== null && opacityBar !== null
      ? opacityBar.mapToItem(panel, 0, 0).y >= colorGrid.mapToItem(panel, 0, colorGrid.height).y : false)
    kv("panel.opacityFullWidth", colorGrid !== null && opacityBar !== null
      ? Math.abs(opacityBar.width - colorGrid.width) < 0.5 : false)
    kv("panel.titleRule", titleRule !== null)
    kv("panel.titleRuleStartsAfterTitle", titleRule !== null && styleTitle !== null
      ? titleRule.mapToItem(panel, 0, 0).x >= styleTitle.mapToItem(panel, styleTitle.width, 0).x - 0.5
      : false)
    const opacityFill = probe.named(panel, "canvasOpacityBarFill")
    kv("panel.opacityFillExists", opacityFill !== null)
    kv("panel.opacityFillColor", opacityFill !== null ? String(opacityFill.color) : "")
    kv("panel.opacityFillExpected", Ui.solid("foreground_0"))
    kv("panel.opacityFillForeground", opacityFill !== null
      && String(opacityFill.color).toLowerCase() === String(Ui.solid("foreground_0")).toLowerCase())
    const hueAnchor = probe.named(panel, "canvasHueAnchor")
    const colorPreview = probe.named(panel, "canvasColorPreview")
    kv("panel.hueAnchorRadius", hueAnchor !== null ? hueAnchor.radius : -1)
    kv("panel.colorPreviewRadius", colorPreview !== null ? colorPreview.radius : -1)
    kv("panel.expectedRadius", RoundingPolicy.radius)
    const fillGrid = probe.named(panel, "canvasFillGrid")
    const dashGrid = probe.named(panel, "canvasDashGrid")
    function chipsIn(grid) {
      const out = []
      if (grid === null) return out
      const kids = grid.children
      for (let i = 0; i < kids.length; i++) {
        if (kids[i].border !== undefined) out.push(kids[i])
      }
      return out
    }
    const fillChips = chipsIn(fillGrid)
    const dashChips = chipsIn(dashGrid)
    let fillBordered = fillChips.length === 4
    for (let i = 0; i < fillChips.length; i++) {
      if (fillChips[i].border.width !== 1) fillBordered = false
    }
    kv("panel.fillChips", fillChips.length)
    kv("panel.fillRestingBorders", fillBordered)
    kv("panel.dashChips", dashChips.length)
    kv("panel.dashColumns", dashGrid !== null ? dashGrid.columns : -1)
    const lastDash = dashChips.length > 0 ? dashChips[dashChips.length - 1] : null
    kv("panel.dashSpansPane", lastDash !== null
      && Math.abs((lastDash.x + lastDash.width) - dashGrid.width) < 1)
    const labelReveal = probe.named(panel, "canvasRevealLabel")
    kv("panel.labelRevealPlain", labelReveal !== null && labelReveal.shown)
    a.text = "label"
    win.styleRevision++
    syncPanel()
    kv("panel.labelRevealText", labelReveal !== null && labelReveal.shown)
    a.text = ""
    win.styleRevision++
    syncPanel()
    const labelAlign = probe.allNamed(panel, "canvasLabelAlignChip", [])
    const labelValign = probe.allNamed(panel, "canvasLabelValignChip", [])
    const arrowKind = probe.allNamed(panel, "canvasArrowKindChip", [])
    const lineSpline = probe.allNamed(panel, "canvasLineSplineChip", [])
    kv("panel.labelAlignSpan", labelAlign.length === 3
      ? Math.round(labelAlign[0].width * 3 + 2 * 4) : -1)
    kv("panel.labelValignSpan", labelValign.length === 3
      ? Math.round(labelValign[0].width * 3 + 2 * 4) : -1)
    kv("panel.arrowKindSpan", arrowKind.length === 2
      ? Math.round(arrowKind[0].width * 2 + 4) : -1)
    kv("panel.lineSplineSpan", lineSpline.length === 2
      ? Math.round(lineSpline[0].width * 2 + 4) : -1)

    resetDocument()
    const styleText = add("text", { x: 0, y: 0, w: 80, h: 30, text: "style", autoSize: true })
    win.select([styleText.id])
    syncPanel()
    const textReveal = probe.named(panel, "canvasRevealTextStyle")
    kv("panel.textStyleReveal", textReveal !== null && textReveal.shown)
    kv("panel.textStyleHeight", textReveal !== null ? textReveal.height : 0)
    const richChips = probe.allNamed(panel, "canvasRichStyleChip", [])
    const alignChips = probe.allNamed(panel, "canvasTextAlignChip", [])
    kv("panel.richChips", richChips.length)
    kv("panel.alignChips", alignChips.length)
    kv("panel.richSpan", richChips.length === 3
      ? Math.round(richChips[0].width * 3 + 2 * 4) : -1)
    kv("panel.alignSpan", alignChips.length === 3
      ? Math.round(alignChips[0].width * 3 + 2 * 4) : -1)
    kv("panel.contentWidth", panel.width - 24)
    kv("panel.customOpen", panel.customOpen)
    panel.openCustom()
    kv("panel.customOpened", panel.customOpen)
    panel.closeCustom()
    kv("panel.customClosed", panel.customOpen === false)

    const action = probe.named(panel, "canvasAction_duplicate")
    kv("panel.actionSlot", action !== null)
    kv("panel.actionEnabled", action !== null ? action.enabled : false)
  }

  property string discardedImage: ""
  property string savedImage: ""

  function addManagedImage() {
    const path = Paths.canvasImagesDir + "/" + Model.randomId() + ".png"
    win._writeText(path, "managed image fixture")
    win._pendingImage = path
    win._pendingImageOrigin = Quickshell.env("CANVAS_TEST_PNG")
    win._placeImage()
    return path
  }

  function runFiles() {
    const base = "/tmp/vb-canvas-probe-" + Date.now() + ".canvas"
    const other = base + ".copy.canvas"
    const bad = base + ".bad.canvas"
    resetDocument()
    add("geo", { x: 0, y: 0, w: 10, h: 10 })
    kv("file.save", win._saveTo(base, null))
    kv("file.currentPath", win.currentPath === base)
    kv("file.clean", win.dirty === false)
    const first = Model.parse(win._readText(base))
    kv("file.savedShapes", Object.keys(first.shapes).length)
    kv("file.savedName", first.name)
    kv("file.tabPath", win.tabs.filter(t => t.tabId === win.activeTabId)[0].path === base)
    add("geo", { x: 20, y: 0, w: 10, h: 10 })
    win.activeTab.dirty = true
    kv("file.resave", win._saveTo(base, null))
    kv("file.resavedShapes", Object.keys(Model.parse(win._readText(base)).shapes).length)
    add("geo", { x: 40, y: 0, w: 10, h: 10 })
    win.autosave()
    kv("file.autosaveShapes", Object.keys(Model.parse(win._readText(base)).shapes).length)
    const external = Model.stringify(Model.newDrawing({ name: "External" }), true)
    win._writeText(base, external)
    win.autosave()
    kv("file.autosavePreservesExternalEdit", win._readText(base) === external)
    win._saveTo(base, null)

    const pathTab = win.activeTabId
    win.newTab()
    const tabsAfterNew = win.tabs.length
    kv("file.openExisting", win.openPath(base))
    kv("file.existingTabs", win.tabs.length === tabsAfterNew)
    kv("file.existingActive", win.activeTabId === pathTab)
    kv("file.missing", win.openPath(base + ".missing"))
    win._writeText(bad, "not a canvas document")
    kv("file.invalid", win.openPath(bad))
    win._writeText(other, win._readText(base))
    const beforeCopy = win.tabs.length
    kv("file.openCopy", win.openPath(other))
    kv("file.copyTab", win.tabs.length === beforeCopy + 1)
    kv("file.copyShapes", win.visibleShapes().length)

    resetDocument()
    add("text", { x: 0, y: 0, w: 40, h: 20, text: "recover", autoSize: true })
    win.activeTab.path = ""
    win.autosave()
    kv("file.recoveryWritten", win.recoveryAvailable)
    win._checkRecovery()
    kv("file.recoveryDetected", win.recoveryAvailable)
    win.restoreRecovery()
    kv("file.recoveredShapes", win.visibleShapes().length)
    kv("file.recoveredDirty", win.dirty)
    kv("file.recoveryCleared", win.recoveryAvailable === false)
    win._writeText(win._recoveryPath(), "not a canvas document")
    win.recoveryAvailable = true
    win._checkRecovery()
    kv("file.recoveryCorrupt", win.recoveryAvailable === false)

    // An open text transaction never reaches the document's own file.
    resetDocument()
    const openText = add("text", { x: 0, y: 0, w: 80, h: 30, text: "open", autoSize: true })
    const editPath = base + ".editing.canvas"
    win.activeTab.path = editPath
    win.activeTab.dirty = true
    const contentSurface = probe.named(win.window.contentItem, "canvasSurface")
    contentSurface.beginTextEdit(openText.id)
    kv("file.autosaveEditorOpen", win.textEditing)
    win.autosave()
    kv("file.autosaveSkipsEditing", win._readText(editPath) === "")
    contentSurface.commitEditor()
    win.autosave()
    kv("file.autosaveAfterEditor", win._readText(editPath) !== "")
    Exec.rm(editPath)

    // Returning to the save point clears the dirty state.
    resetDocument()
    const undoPath = base + ".undo.canvas"
    const undoShape = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    kv("file.savePoint", win._saveTo(undoPath, null))
    // Moving the camera writes page view state, but not document content.
    win.setCamera(50, 50, 1)
    win.beginEdit("move")
    undoShape.x += 15
    win.touch()
    win.commitEdit()
    kv("file.editedDirty", win.dirty)
    win.undo()
    kv("file.undoClean", win.dirty === false)
    win.redo()
    kv("file.redoDirty", win.dirty === true)
    win.undo()
    Exec.rm(undoPath)

    // Discarding a dirty untitled tab retires the recovery copy it owned.
    resetDocument()
    const tabsBeforeDiscard = win.tabs.length
    probe.discardedImage = probe.addManagedImage()
    win.autosave()
    const privateUrl = Paths.toFileUrl(probe.discardedImage)
    win._provisionalImages.clear()
    win._checkRecovery()
    kv("file.recoveryTracksImage", win._provisionalImages.has(privateUrl))
    kv("file.privateImageBeforeDiscard", win._readText(probe.discardedImage) === "managed image fixture")
    kv("file.recoveryDiscardReady", win.recoveryAvailable)
    const recoveryOwner = win.activeTabId
    // Saving and closing a different tab leaves the owner's copy alone.
    win.newTab()
    probe.savedImage = probe.addManagedImage()
    const otherPath = base + ".other.canvas"
    kv("file.saveKeepsOtherRecovery", win._saveTo(otherPath, null)
      && win.recoveryAvailable === true && win._recoveryOwner === recoveryOwner)
    win.closeTab()
    kv("file.closeSavedTabKeepsRecovery", win.activeTabId === recoveryOwner
      && win.recoveryAvailable === true)
    Exec.rm(otherPath)
    win.closeTab()
    win.resolvePrompt("discard")
    kv("file.recoveryDiscardClears", !win.recoveryAvailable
      && win._readText(win._recoveryPath()) === "{}")
    win.newTab()
    kv("file.recoveryDiscardReopens", win.tabs.length === tabsBeforeDiscard)

    Exec.rm(base)
    Exec.rm(other)
    Exec.rm(bad)
    Exec.rm(win._recoveryPath())
  }

  function runAux() {
    resetDocument()
    const image = add("image", { x: 20, y: 20, w: 200, h: 100 })
    win.doc.assets.picture = { id: "picture", type: "image", name: "p.png", mime: "image/png", src: "file:///p.png", w: 400, h: 200 }
    image.assetId = "picture"
    image.crop = { topLeft: { x: 0.25, y: 0.25 }, bottomRight: { x: 0.75, y: 0.75 } }
    win.select([image.id])
    crop.host = win
    crop.shapeId = image.id
    crop._load()
    kv("crop.shape", crop.shape !== null)
    kv("crop.asset", crop.asset !== null)
    kv("crop.imageW", crop.imageW)
    kv("crop.loadedLeft", crop.cropLeft)
    kv("crop.loadedRight", crop.cropRight)
    crop.cropLeft = 0.8
    crop.cropTop = 0.8
    crop.cropRight = 0.1
    crop.cropBottom = 0.1
    crop._clampCrop()
    kv("crop.clamped", crop.cropRight >= crop.cropLeft + 0.02 && crop.cropBottom >= crop.cropTop + 0.02)
    win.setImageCrop(image.id, { topLeft: { x: 0.1, y: 0.2 }, bottomRight: { x: 0.9, y: 0.8 } })
    kv("crop.applied", image.crop.topLeft.y)
    win.setImageCrop(image.id, { topLeft: { x: 0, y: 0 }, bottomRight: { x: 1, y: 1 } })
    kv("crop.fullRemoved", image.crop === null)

    crop.shapeId = image.id
    crop._load()
    const cropTitle = probe.named(crop, "canvasCropTitle")
    const cropCard = probe.named(crop, "canvasCropCard")
    const cropFooter = probe.named(crop, "canvasCropFooter")
    const cropButtons = probe.named(crop, "canvasCropButtons")
    const cropApply = probe.named(crop, "canvasCropApply")
    const cropSummary = probe.named(crop, "canvasCropSummary")
    const cropHandle = probe.named(crop, "canvasCropHandle_tl")
    kv("crop.titleSize", cropTitle !== null ? cropTitle.font.pixelSize : -1)
    kv("crop.hasClose", probe.named(crop, "canvasCropClose") !== null)
    kv("crop.footerFits", cropFooter !== null && cropButtons !== null && cropApply !== null
      && cropButtons.x + cropApply.x + cropApply.width <= cropFooter.width)
    kv("crop.footerWidth", cropFooter !== null ? cropFooter.width : -1)
    kv("crop.applyRight", cropButtons !== null && cropApply !== null
      ? cropButtons.x + cropApply.x + cropApply.width : -1)
    kv("crop.applyWidth", cropApply !== null ? cropApply.width : -1)
    kv("crop.summaryWidth", cropSummary !== null ? cropSummary.width : -1)
    kv("crop.hasReset", probe.named(crop, "canvasCropReset") !== null)
    kv("crop.applyInitiallyDisabled", cropApply !== null && cropApply.enabled === false)
    crop.cropLeft = 0.2
    kv("crop.applyEnabled", cropApply !== null && cropApply.enabled === true)
    kv("crop.cropDirty", crop.cropDirty)
    kv("crop.bottomGap", cropCard !== null && cropFooter !== null
      ? cropCard.height - (cropCard.contentArea.y + cropFooter.y + cropFooter.height) : -1)
    kv("crop.handleRadius", cropHandle !== null ? cropHandle.radius : -1)
    kv("crop.expectedRadius", RoundingPolicy.radius)
    kv("crop.cardHeight", cropCard !== null ? cropCard.height : -1)
    crop.shapeId = ""

    kv("toolbar.tools", toolbar.tools.length)
    kv("toolbar.ids", toolbar.tools.map(t => t.id).join(","))
    kv("toolbar.width", toolbar.width)
    kv("toolbar.palette", toolbar.paletteOpen)
    const geoSections = probe.allNamed(toolbar, "canvasGeoSection", [])
    kv("toolbar.geoSections", geoSections.length)
    kv("toolbar.geoLabels", geoSections.map(s => s.children.length > 0 ? s.children[0].text : "").join(","))
    kv("minimap.size", minimap.width + "x" + minimap.height)
    kv("minimap.host", minimap.host !== null)
    const minimapInput = probe.named(minimap, "canvasMinimapInput")
    kv("minimap.inputBlocksRight", minimapInput !== null
      && (minimapInput.acceptedButtons & Qt.RightButton) !== 0)
    const beforeCamera = { x: win.camX, y: win.camY, zoom: win.zoom }
    win.setCamera(0, 0, 1)
    const minimapAtOne = minimap.projection(minimap.width, minimap.height)
    win.setCamera(0, 0, 2)
    const minimapAtTwo = minimap.projection(minimap.width, minimap.height)
    kv("minimap.zoomScales", Math.abs(minimapAtTwo.scale - minimapAtOne.scale * 2) < 0.00001)
    kv("minimap.zoomCenters", Math.abs(minimapAtTwo.x - minimap.width / 2) < 0.00001
      && Math.abs(minimapAtTwo.y - minimap.height / 2) < 0.00001)
    const dragged = minimap.cameraAfterDrag({ x: 10, y: 20, camX: 100, camY: 200 }, 30, 60, 2)
    kv("minimap.dragCamera", dragged !== null ? dragged.x + "," + dragged.y : "none")
    win.setCamera(beforeCamera.x, beforeCamera.y, beforeCamera.zoom)
    kv("zoom.readout", probe.named(toolbar, "canvasZoomText") !== null)
  }

  function runLayout() {
    kv("file.privateImageDeleted", win._readText(probe.discardedImage) === "")
    kv("file.savedImagePreserved", win._readText(probe.savedImage) === "managed image fixture")
    kv("probe.stateRoot", Paths.vibraniumState)
    kv("probe.recoveryPath", win._recoveryPath())
    const content = win.window.contentItem
    const chips = probe.allNamed(content, "canvasTabChip", [])
    const labels = probe.allNamed(content, "canvasTabLabel", [])
    const newTab = probe.named(content, "canvasNewTab")
    const closeTabs = probe.allNamed(content, "canvasTabClose", [])
    const closeHoverIcon = closeTabs.length > 0
      ? probe.named(closeTabs[0], "iconButtonHoverIcon") : null
    const clear = probe.named(content, "canvasClearAll")
    const zoom = probe.named(content, "canvasZoomReadout")
    const topBar = probe.named(content, "canvasTopBar")
    const tabsBar = probe.named(content, "canvasTabs")
    const toolbarItem = probe.named(content, "canvasToolbar")
    const styleDock = probe.named(content, "canvasStyleDock")
    const minimapWindow = probe.named(content, "canvasMinimap")
    const topShield = probe.named(content, "canvasTopBarShield")
    const toolbarShield = probe.named(content, "canvasToolbarShield")
    const styleShield = probe.named(content, "canvasStyleDockShield")
    kv("layout.chips", chips.length)
    kv("layout.chipXs", chips.map(c => Math.round(c.x)).join(","))
    kv("layout.chipWidths", chips.map(c => Math.round(c.width)).join(","))
    kv("layout.focusDock", win.styleDockWidth)
    kv("layout.focusTop", win.topBarShown)
    kv("layout.focusToolbar", win.toolbarShown)
    kv("layout.focusStyle", win.styleDockShown)
    kv("layout.focusMode", win.focusMode)
    kv("layout.focusHoverFlags", win.topBarHovered + "," + win.toolbarHovered + ","
      + win.styleDockHovered + "," + win.toolbarPaletteOpen + "," + win.menuOpen
      + "," + win.helpOpen + "," + win.promptOpen)
    kv("layout.focusNearFlags", win.hoverNearTop + "," + win.hoverNearLeft + "," + win.hoverNearRight)
    kv("layout.hoverHandlersFound", probe.hoverHandlersFound)
    kv("layout.focusTopHidden", topBar !== null && topBar.y <= -topBar.height + 0.5)
    kv("layout.focusToolbarHidden", toolbarItem !== null && toolbarItem.x <= -toolbarItem.width + 0.5)
    kv("layout.tabsCentered", topBar !== null && tabsBar !== null
      && Math.abs((tabsBar.y + tabsBar.height / 2) - topBar.height / 2) <= 1)
    kv("layout.newTabIconSize", newTab !== null ? newTab.iconSize : -1)
    kv("layout.newTabTip", newTab !== null ? newTab.tipText : "missing")
    kv("layout.closeTabTip", closeTabs.length > 0 ? closeTabs[0].tipText : "missing")
    kv("layout.closeTabHoverColor", closeTabs.length > 0 ? closeTabs[0].hoverColorKey : "")
    kv("layout.closeTabHoverIconColor", closeHoverIcon !== null ? closeHoverIcon.colorKey : "")
    kv("layout.closeTabHoverGated", closeTabs.length > 0
      && closeTabs[0].animationsEnabled === MotionPolicy.enabled)
    kv("layout.closeTabHoverRest", closeHoverIcon !== null ? closeHoverIcon.opacity : -1)
    const toolbarBg = toolbarItem !== null && toolbarItem.children.length > 0
      ? toolbarItem.children[0] : null
    const stylePanel = probe.named(content, "canvasStylePanel")
    const styleBg = stylePanel !== null && stylePanel.children.length > 0
      ? stylePanel.children[0] : null
    const minimapBg = minimap.children.length > 0 ? minimap.children[0] : null
    kv("layout.topBarBorderAlpha", topBar !== null ? topBar.border.color.a : -1)
    kv("layout.toolbarBorderAlpha", toolbarBg !== null ? toolbarBg.border.color.a : -1)
    kv("layout.styleBorderAlpha", styleBg !== null ? styleBg.border.color.a : -1)
    kv("layout.minimapBorderAlpha", minimapBg !== null ? minimapBg.border.color.a : -1)
    kv("layout.minimapBorderContrast", minimapBg !== null
      && String(minimapBg.border.color).toLowerCase()
        === String(Ui.mix("background_0", "foreground_1", minimap.dark ? 0.2 : 0.35)).toLowerCase())
    kv("layout.minimapBelowStyle", minimapWindow !== null && styleDock !== null
      && minimapWindow.z < styleDock.z)
    kv("layout.hoverBand", win.chromeHoverBand)
    kv("layout.topBarShield", topShield !== null && topBar !== null
      && topShield.width === topBar.width && topShield.height === topBar.height
      && (topShield.acceptedButtons & Qt.RightButton) !== 0)
    kv("layout.toolbarShield", toolbarShield !== null && toolbarItem !== null
      && toolbarShield.width === toolbarItem.width && toolbarShield.height === toolbarItem.height
      && (toolbarShield.acceptedButtons & Qt.RightButton) !== 0)
    kv("layout.styleShield", styleShield !== null && styleDock !== null
      && styleShield.width === styleDock.width && styleShield.height === styleDock.height
      && (styleShield.acceptedButtons & Qt.RightButton) !== 0)
    kv("layout.styleDockExists", styleDock !== null)
    win.hoverNearTop = true
    win.hoverNearLeft = true
    win.hoverNearRight = true
    kv("layout.focusTopReveal", win.topBarShown)
    kv("layout.focusToolbarReveal", win.toolbarShown)
    kv("layout.focusStyleReveal", win.styleDockShown)
    kv("layout.tabsMatch", chips.length === win.tabs.length)
    kv("layout.chipHeight", chips.length > 0 ? chips[0].height : -1)
    kv("layout.newTabHeight", newTab !== null ? newTab.height : -1)
    kv("layout.leftGrowing", chips.length > 1 ? chips[1].x >= chips[0].x + chips[0].width : true)
    kv("layout.labels", labels.length)
    kv("layout.labelsMatch", labels.length === chips.length)
    const labelTab = win.tabs[0]
    if (labelTab !== undefined) labelTab.dirty = true
    kv("layout.dirtyLabelAccent", labels.length > 0
      && String(labels[0].color).toLowerCase() === String(Ui.solid("accent")).toLowerCase())
    if (labelTab !== undefined) labelTab.dirty = false
    const toastLabel = probe.named(content, "canvasToastLabel")
    kv("layout.toastFont", toastLabel !== null ? toastLabel.font.pixelSize : -1)
    kv("layout.labelLeft", labels.length > 0 ? labels[0].horizontalAlignment : -1)
    kv("layout.clear", clear !== null)
    kv("layout.clearColor", clear !== null ? clear.color : "")
    kv("layout.clearName", clear !== null ? clear.name : "")
    kv("layout.clearColorKey", clear !== null ? clear.colorKey : "")
    kv("layout.zoom", zoom !== null)
    kv("layout.zoomChildren", zoom !== null ? zoom.children.length : -1)
    kv("layout.topBar", probe.named(content, "canvasTopBar") !== null)
    kv("layout.fileMenu", probe.named(content, "canvasFileMenu") !== null)
    kv("layout.contextMenu", probe.named(content, "canvasContextMenu") !== null)
    kv("layout.help", probe.named(content, "canvasHelpCard") !== null)
    kv("layout.prompt", probe.named(content, "canvasPromptCard") !== null)
    kv("layout.toast", probe.named(content, "canvasToast") !== null)

    // The last tab is a window close, not a replacement document.
    win.activeTab.dirty = false
    if (win.tabs.length > 0) {
      win.tabs = [win.tabs[0]]
      win._activateTab(win.tabs[0].tabId)
      win.activeTab.dirty = false
      win.closeTab()
    }
    kv("layout.closeLastTabs", win.tabs.length)
    kv("layout.closeLastActive", win.activeTabId === "")
  }

  property string exportTestSource: ""
  property string exportTestPath: ""

  function runInvariants() {
    // Theme mode owns the light/dark decision; changing it must re-derive the
    // bool every painter reads on the same turn.
    resetDocument()
    win.setThemeMode("dark")
    kv("theme.derivedDark", win.themeMode === "dark" && win.dark)
    win.setThemeMode("system")
    kv("theme.derivedSystem", win.themeMode === "system" && win.dark === win.systemDark)
    win.setThemeMode("light")
    kv("theme.derivedLight", win.themeMode === "light" && win.dark === false)

    // Arming a geometry goes through the tool action, so an open text editor
    // commits before the tool changes.
    resetDocument()
    win.setTool("text")
    const geoText = add("text", { x: 0, y: 0, w: 80, h: 30, text: "geo", autoSize: true })
    const contentSurface = probe.named(win.window.contentItem, "canvasSurface")
    contentSurface.beginTextEdit(geoText.id)
    kv("tool.geoEditorOpen", win.textEditing)
    win.setGeo("ellipse")
    kv("tool.geoCommitsEditor", win.textEditing === false)
    kv("tool.geoArmed", win.tool === "geo" && win.geo === "ellipse")

    // Replacing a document advances the generation pending pickers check.
    const epochBefore = win._docEpoch
    win._loadActiveDoc(Model.newDrawing(), "")
    kv("doc.epochAdvances", win._docEpoch === epochBefore + 1)

    // A style change during inline editing belongs to the editor's own
    // transaction; cancelling must still roll the whole edit back.
    resetDocument()
    const styleText = add("text", { x: 0, y: 0, w: 40, h: 20, text: "abc", autoSize: true })
    win.select([styleText.id], false)
    contentSurface.beginTextEdit(styleText.id)
    win.applyStyle("color", "#ff0000")
    const styledLive = Model.shapeById(win.doc, styleText.id)
    kv("style.editingAppliesLive", win.textEditing === true && win.dirty === true
      && styledLive !== null && styledLive.color === "#ff0000")
    contentSurface.cancelEditor()
    const styledRestored = Model.shapeById(win.doc, styleText.id)
    kv("style.editingCancelRestores", win.textEditing === false
      && styledRestored !== null && styledRestored.color === "black")

    // A single image import owns the pipeline, and switching tabs retires it
    // rather than letting a late decode land in the new document.
    resetDocument()
    kv("image.persistentDir", win._imageAssetDir)
    const firstImport = win._queueImage("/tmp/vb-canvas-import-a.png")
    const output = win.imageAssetDirProc.nextOutput
    kv("image.filename", /^[a-z0-9]{18}\.png$/i.test(output.split("/").pop()))
    const secondImport = win._queueImage("/tmp/vb-canvas-import-b.png")
    kv("image.singleFlight", firstImport === true && secondImport === false
      && win._pendingImage !== "")
    const importSeq = win._imageSeq
    const tabsBeforeImport = win.tabs.length
    win.newTab()
    kv("image.tabSwitchCancels", win._pendingImage === "" && win._imageSeq > importSeq)
    win.closeTabAt(win.activeTabId)
    kv("image.tabSwitchRestores", win.tabs.length === tabsBeforeImport)

    // A clipboard read does not follow the user into another tab.
    const clipShapeId = Model.uid("shape")
    const clipShapes = {}
    clipShapes[clipShapeId] = {
      id: clipShapeId, type: "geo", geo: "rectangle",
      page: win.pageId, parent: win.pageId, x: 0, y: 0, w: 10, h: 10
    }
    win._clipboardFallback = { shapes: clipShapes, bindings: {}, assets: {}, pastes: 0 }
    win._clipboardPastePending = true
    win._clipboardTab = win.activeTabId
    win.newTab()
    const freshTab = win.tabs.filter(t => t.tabId === win.activeTabId)[0]
    kv("tabs.newSavePoint", freshTab !== undefined
      && freshTab.savedText === Model.savedText(win.doc))
    win._finishClipboardPaste()
    kv("clipboard.tabSwitchCancels", win._clipboardPastePending === false
      && win._clipboardFallback === null && win.visibleShapes().length === 0)
    win.closeTab()

    // A newer export retires an older pending one, and its grab can no longer
    // clear the state owned by the new request.
    resetDocument()
    add("geo", { x: 0, y: 0, w: 20, h: 20 })
    win.exportKind = "png"
    win.exportIds = []
    const exportItem = probe.named(win.window.contentItem, "canvasExportCanvas")
    win._export("/tmp/vb-canvas-export-a.png")
    const firstExportSeq = win._exportSeq
    const firstExportPath = exportItem !== null ? exportItem.pendingPath : ""
    win._export("/tmp/vb-canvas-export-b.png")
    kv("export.retired", win._exportSeq === firstExportSeq + 1)
    kv("export.replaced", exportItem !== null && exportItem.pendingPath !== firstExportPath
      && exportItem.pendingPath.indexOf("vb-canvas-export-b.png") !== -1)
    win._retireExport()
    kv("export.cleared", exportItem !== null && exportItem.pendingPath === ""
      && exportItem.width === 1 && exportItem.height === 1)
    Exec.rm("/tmp/vb-canvas-export-a.png")
    Exec.rm("/tmp/vb-canvas-export-b.png")

    // The SVG image guard follows the page and selection the export writes.
    resetDocument()
    const pageOne = win.pageId
    const vector = add("geo", { x: 0, y: 0, w: 20, h: 20 })
    const pageTwo = Model.addPage(win.doc, "Two")
    win.revision++
    win.doc.assets.pageImage = {
      id: "pageImage", type: "image", name: "p.png", mime: "image/png",
      src: "file:///p.png", w: 10, h: 10
    }
    Model.addShape(win.doc, "image", {
      page: pageTwo.id, parent: pageTwo.id, x: 0, y: 0, w: 10, h: 10,
      assetId: "pageImage"
    })
    Model.switchPage(win.doc, pageOne)
    win.revision++
    win.exportIds = [vector.id]
    kv("export.selectionIgnoresImages", win._exportImageSources().length === 0)
    win.exportIds = []
    kv("export.pageIgnoresOffPageImages", win._hasImages() === false)
    Model.switchPage(win.doc, pageTwo.id)
    win.revision++
    win.exportIds = []
    kv("export.pageFindsImage", win._hasImages() === true
      && win._exportImageSources().length === 1)
    win.exportIds = [vector.id]
    kv("export.pageGuardIgnoresSelection", win._hasImages() === true
      && win._exportImageSources().length === 0)
    // The export keeps the page it started on even if the view switches.
    win.exportIds = []
    win.exportPageId = pageTwo.id
    Model.switchPage(win.doc, pageOne)
    win.revision++
    kv("export.capturedPage", win._exportImageSources().length === 1)
    win.exportPageId = ""
    win.exportIds = []
  }

  function runQuality() {
    resetDocument()
    kv("dash.count", Theme.dashes.length)
    kv("dash.ids", Theme.dashes.map(d => d.id).join(","))
    kv("dash.hasDraw", Theme.dashes.some(d => d.id === "draw"))
    kv("dash.xlDottedGap", Theme.dashArray("dotted", 13)[1])

    win.setThemeMode("light")
    kv("theme.light", win.themeMode === "light" && win.dark === false)
    win.cycleTheme()
    kv("theme.dark", win.themeMode === "dark" && win.dark === true)
    win.cycleTheme()
    kv("theme.system", win.themeMode === "system" && win.dark === win.systemDark)
    const themeButton = probe.named(win.window.contentItem, "canvasThemeButton")
    kv("theme.icon", themeButton !== null ? themeButton.name : "")
    kv("theme.tip", themeButton !== null ? themeButton.tipText : "")
    win.setThemeMode("light")

    resetDocument()
    // A creation tool draws over whatever is beneath the pointer, selected
    // or not; the existing object is not a target.
    const covered = add("geo", { x: 0, y: 0, w: 100, h: 100 })
    win.setTool("geo")
    win.select([covered.id])
    surface.press(210, 160, Qt.LeftButton, 0)
    surface.move(290, 240, 0)
    surface.release(290, 240, 0)
    kv("create.overObjectCount", win.visibleShapes().length === 2)
    kv("create.overObjectSelects", win.selection.length === 1
      && win.selection[0] !== covered.id)
    // The finished tool hands back Select with the new box selected, so a
    // drag on it moves the object rather than drawing over it.
    kv("create.finishesTool", win.tool === "select")
    const freshId = win.selection.length === 1 ? win.selection[0] : ""
    const freshBefore = freshId !== "" ? Model.shapeById(win.doc, freshId) : null
    const freshX = freshBefore !== null ? freshBefore.x : 0
    surface.press(250, 200, Qt.LeftButton, 0)
    kv("create.autoBoxMode", surface._modeName)
    surface.move(260, 210, 0)
    surface.release(260, 210, 0)
    const freshAfter = freshId !== "" ? Model.shapeById(win.doc, freshId) : null
    kv("create.autoBoxMoved", freshAfter !== null && freshAfter.x === freshX + 10)

    // Q (sticky) keeps the tool armed: the next press draws another shape
    // over the selected box instead of moving it.
    resetDocument()
    win.setTool("geo")
    win.toolLocked = true
    surface.press(100, 100, Qt.LeftButton, 0)
    surface.move(160, 160, 0)
    surface.release(160, 160, 0)
    const stickyFirst = win.selection.length === 1 ? win.selection[0] : ""
    const stickyShape = stickyFirst !== "" ? Model.shapeById(win.doc, stickyFirst) : null
    const stickyX = stickyShape !== null ? stickyShape.x : 0
    kv("create.stickyKeepsTool", win.tool === "geo")
    surface.press(130, 130, Qt.LeftButton, 0)
    surface.move(150, 150, 0)
    surface.release(150, 150, 0)
    const stickyAfter = stickyFirst !== "" ? Model.shapeById(win.doc, stickyFirst) : null
    kv("create.stickyDrawsAgain", win.visibleShapes().length === 2
      && stickyAfter !== null && stickyAfter.x === stickyX)
    win.toolLocked = false

    // Freehand is ink, not a box: drawing ends with the draw tool still
    // armed, no selection frame, and a second stroke on top draws again.
    resetDocument()
    win.setTool("draw")
    surface.press(100, 100, Qt.LeftButton, 0)
    surface.move(140, 140, 0)
    surface.release(140, 140, 0)
    kv("draw.keepsTool", win.tool === "draw")
    kv("draw.noBox", win.selection.length === 0)
    surface.press(120, 120, Qt.LeftButton, 0)
    surface.move(160, 160, 0)
    surface.release(160, 160, 0)
    kv("draw.drawsOverStroke", win.visibleShapes().length === 2)
    win.setTool("select")

    // finishTool must not commit an open editor; setTool is the one that
    // closes it.
    resetDocument()
    win.setTool("text")
    const editShape = add("text", { x: 0, y: 0, w: 80, h: 30, text: "edit", autoSize: true })
    surface.beginTextEdit(editShape.id)
    kv("finish.editorOpen", surface.textEditing)
    win.finishTool()
    kv("finish.toolSelect", win.tool === "select")
    kv("finish.editorStays", surface.textEditing)
    surface.cancelEditor()

    resetDocument()
    const keptSelection = add("geo", { x: 0, y: 0, w: 10, h: 10 })
    win.select([keptSelection.id])
    win.setTool("select")
    kv("tool.selectKeepsSelection", win.selection.length === 1)
    win.setTool("arrow")
    kv("tool.switchClears", win.selection.length === 0)
    win.setTool("select")

    win.activeTab.selection = []
    surface.press(100, 100, Qt.LeftButton, 0)
    surface.move(108, 108, 0)
    surface.release(108, 108, 0)
    const shapes = win.visibleShapes()
    const tiny = shapes.length > 0 ? shapes[shapes.length - 1] : null
    kv("size.geoMin", tiny !== null && tiny.w >= 10 && tiny.h >= 10)

    resetDocument()
    win.setTool("arrow")
    const arrowCount = win.visibleShapes().length
    surface.press(120, 120, Qt.LeftButton, 0)
    surface.move(124, 123, 0)
    surface.release(124, 123, 0)
    kv("size.arrowMin", win.visibleShapes().length === arrowCount)

    resetDocument()
    const note = add("note", { x: 0, y: 0, w: 10, h: 10 })
    win.select([note.id])
    const min = surface._selectionMinSize()
    kv("size.noteMin", min.w + "," + min.h)

    // Drag a note's east handle through its west edge. The 40px class floor
    // must survive the mirroring rather than collapsing the note to 2px.
    const resizing = add("note", { x: -100, y: -100, w: 200, h: 200 })
    win.select([resizing.id])
    surface.press(300, 150, Qt.LeftButton, 0)
    surface.move(105, 150, 0)
    surface.release(105, 150, 0)
    const resized = Model.shapeById(win.doc, resizing.id)
    kv("size.noteResizeMin", resized !== null && resized.w >= 40 && resized.h >= 40)

    win.setTool("select")
    toolbar.geoOpen = true
    toolbar.activateTool("geo")
    kv("toolbar.paletteInactive", toolbar.geoOpen === false)
    win.setTool("geo")
    toolbar.activateTool("geo")
    kv("toolbar.paletteActive", toolbar.geoOpen === true)
    toolbar.activateTool("geo")
    kv("toolbar.paletteClosed", toolbar.geoOpen === false)
    win.setTool("select")

    const fixture = String(Quickshell.env("CANVAS_TEST_PNG") || "")
    const out = String(Quickshell.env("CANVAS_TEST_OUT") || "")
    if (fixture !== "" && out !== "") {
      resetDocument()
      const image = add("image", { x: 0, y: 0, w: 40, h: 40 })
      const src = Paths.toFileUrl(fixture)
      win.doc.assets.exportPicture = {
        id: "exportPicture", type: "image", name: "pixel.png", mime: "image/png",
        src: src, w: 1, h: 1
      }
      image.assetId = "exportPicture"
      win.exportKind = "png"
      win.exportIds = []
      probe.exportTestSource = src
      probe.exportTestPath = out
      win._export(out)
      exportTestTimer.start()
    } else {
      kv("export.imageTest", false)
    }
  }

  function run() {
    try { probe.runFacade() } catch (e) { probe.fail("facade", e) }
    try { probe.runWindowContract() } catch (e) { probe.fail("window", e) }
    try { probe.runEditing() } catch (e) { probe.fail("editing", e) }
    try { probe.runKeyboard() } catch (e) { probe.fail("keyboard", e) }
    try { probe.runContext() } catch (e) { probe.fail("context", e) }
    try { probe.runTabs() } catch (e) { probe.fail("tabs", e) }
    try { probe.runSurface() } catch (e) { probe.fail("surface", e) }
    try { probe.runPanel() } catch (e) { probe.fail("panel", e) }
    try { probe.runFiles() } catch (e) { probe.fail("files", e) }
    try { probe.runAux() } catch (e) { probe.fail("aux", e) }
    try { probe.runInvariants() } catch (e) { probe.fail("invariants", e) }
    try { probe.runQuality() } catch (e) { probe.fail("quality", e) }
    kv("probe.error", probe.failure)
    win.window.visible = true
    win.focusMode = true
    // The headless pointer rests at the top-left corner, which is itself the
    // top/left reveal band. Disable the passive hover handlers for the layout
    // pass so it observes the normal hidden state; the reveal behavior itself
    // is exercised through the shown properties below.
    const content = win.window.contentItem
    const hoverNames = ["canvasChromeHover", "canvasTopBarHover",
      "canvasToolbarHover", "canvasStyleHover"]
    for (let i = 0; i < hoverNames.length; i++) {
      const handler = probe.named(content, hoverNames[i])
      if (handler !== null) {
        handler.enabled = false
        probe.hoverHandlersFound++
      }
    }
    win.hoverNearTop = false
    win.hoverNearLeft = false
    win.hoverNearRight = false
    // The image-export check has to wait for the hidden Canvas to load a real
    // fixture and save the result; its timer starts the layout pass itself.
    if (probe.exportTestPath === "") layoutTimer.start()
  }

  Timer {
    id: bootTimer
    interval: 120
    repeat: false
    running: true
    onTriggered: probe.run()
  }

  property int exportPolls: 0

  // Poll the export completion boundary instead of sleeping a fixed
  // 1100ms: _retireExport (after grabToImage's saveToFile verdict)
  // nulls the request, which clears pendingPath AND collapses the
  // export canvas to 1x1. Both halves are reported; the driver
  // additionally asserts the written file exists and is non-empty,
  // since pendingPath clears on failure retire too.
  Timer {
    id: exportTestTimer
    interval: 25
    repeat: true
    running: false
    onTriggered: {
      const exportCanvas = probe.named(win.window.contentItem, "canvasExportCanvas")
      const retired = exportCanvas !== null && exportCanvas.pendingPath === ""
        && exportCanvas.width === 1 && exportCanvas.height === 1
      if (!retired && ++probe.exportPolls <= 400) return
      exportTestTimer.stop()
      kv("export.canvasFound", exportCanvas !== null)
      kv("export.source", probe.exportTestSource)
      kv("export.pendingValue", exportCanvas !== null ? exportCanvas.pendingPath : "missing")
      kv("export.size", exportCanvas !== null ? exportCanvas.width + "x" + exportCanvas.height : "missing")
      kv("export.imageLoaded", exportCanvas !== null
        && exportCanvas.isImageLoaded(probe.exportTestSource))
      kv("export.pendingCleared", exportCanvas !== null && exportCanvas.pendingPath === "")
      kv("export.canvasRetired", retired)
      kv("export.polls", probe.exportPolls)
      layoutTimer.start()
    }
  }

  Timer {
    id: layoutTimer
    interval: 520
    repeat: false
    running: false
    onTriggered: {
      try { probe.runLayout() } catch (e) { probe.fail("layout", e) }
      console.log("##DONE##")
    }
  }
}
