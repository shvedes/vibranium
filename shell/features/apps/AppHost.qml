pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.apps.canvas
import qs.features.apps.paint
import qs.features.apps.fileManager
import qs.features.apps.textEditor
import "../../common/text/IpcCatalog.js" as Catalog
import "../../common/text/IpcProtocol.js" as Protocol

// App host: the `app` gateway and the host's declared two-app registry. The
// shell's public surface is the catalog, not an arbitrary member of a
// registered object: the old `call(name, verb, argsJson)` escape hatch and the
// native `app audioSettings` shorthand are gone. Every operation below is a
// constant closure over one of the two ids in `apps`, and no argv text ever
// reaches Registry.call as a method name.
Singleton {
  id: root

  readonly property string tag: "app"

  // Canvas has no boot unit, so the host is its one resident importer. Reading
  // the facade's readiness materializes the singleton, which registers the id
  // before any `app` verb can look it up.
  readonly property bool canvasFacadeReady: CanvasApp.facadeReady
  readonly property bool paintFacadeReady: PaintApp.facadeReady
  readonly property bool textEditorFacadeReady: TextEditorApp.facadeReady
  readonly property bool fileManagerFacadeReady: FileManagerApp.facadeReady

  // The host's claim about every app it can dispatch to. Ids are
  // case-sensitive. `verbs` is the public allowlist published by
  // `app call list` and used by dispatch below; it is not an invitation to
  // call any other member of a facade.
  readonly property var apps: [
    {
      id: "audioSettings",
      title: "Audio Settings",
      description: "per-device and per-application volume with stream routing",
      helpSummary: "Audio Settings: native Pavucontrol replacement, with Pipewire node graph included",
      verbs: ["openTab", "selectTab", "status"]
    },
    {
      id: "mediaPlayer",
      title: "Media Player",
      description: "media player and editor with playback, crop, markup and a folder picker",
      helpSummary: "A simple, Vibranium-native media player and editor",
      verbs: ["openPath", "status"],
      // Closing is not a plain hide for a document app: its facade asks before
      // discarding unsaved edits. Other apps answer hide() and need no field.
      closeVerb: "close"
    },
    {
      id: "canvas",
      title: "Canvas",
      description: "native drawing and diagramming with shapes, arrows, frames and export",
      helpSummary: "Canvas: native tldraw-style canvas with plain-JSON documents",
      verbs: ["openPath", "new", "status"],
      closeVerb: "close"
    },
    {
      id: "paint",
      title: "Paint",
      description: "simple raster painting with brush, shapes, fill and four image formats",
      helpSummary: "Paint: native raster painting on a monitor-sized canvas",
      verbs: ["new", "status"],
      closeVerb: "close"
    },
    {
      id: "textEditor",
      title: "Text Editor",
      description: "plain-text editing with line numbers, find and replace, and a status bar",
      helpSummary: "Text Editor: simple plain-text editing with line numbers, find/replace and zoom",
      verbs: ["openPath", "new", "status"],
      closeVerb: "close"
    },
    {
      id: "fileManager",
      title: "File Manager",
      description: "native file browsing, copying, moving, searching and trash",
      helpSummary: "File Manager: native browsing, transfers, search and freedesktop trash",
      verbs: ["openPath", "status"],
      closeVerb: "close"
    }
  ]

  // The fixed per-app allowlist. One table drives dispatch AND the help page
  // returned by `app call list <ID>`, so a verb that is discoverable is
  // exactly a verb that can be invoked. Every argument states its accepted
  // values and every verb carries a concrete, copyable example.
  readonly property var _callSpec: ({
    audioSettings: {
      openTab: {
        usage: "openTab <TAB>", description: "Open Audio Settings with <TAB> focused",
        arguments: [{ name: "TAB", type: "enum",
          values: ["apps", "devices", "recording", "equalizer", "configuration", "graph"],
          summary: "One tab id: apps, devices, recording, equalizer, configuration or graph" }],
        examples: ["vb-shell app call audioSettings openTab configuration"]
      },
      selectTab: {
        usage: "selectTab <TAB>", description: "Select a <TAB> in existing window",
        arguments: [{ name: "TAB", type: "enum",
          values: ["apps", "devices", "recording", "equalizer", "configuration", "graph"],
          summary: "One tab id: apps, devices, recording, equalizer, configuration or graph" }],
        examples: ["vb-shell app call audioSettings selectTab devices"]
      },
      status: { usage: "status", description: "Audio Settings status", literalSummary: true,
        arguments: [], examples: ["vb-shell app call audioSettings status"] }
    },
    mediaPlayer: {
      openPath: {
        usage: "openPath [<PATH>]", description: "Open a media file in <PATH>",
        arguments: [{ name: "PATH", type: "ref", optional: true, summary:
          "One absolute path or `file:` URL; omit it to open the welcome screen" }],
        examples: ["vb-shell app call mediaPlayer openPath /home/user/Pictures/my-image.png",
          "vb-shell app call mediaPlayer openPath"]
      },
      status: { usage: "status", description: "Media Player status",
        arguments: [], examples: ["vb-shell app call mediaPlayer status"] }
    },
    canvas: {
      openPath: {
        usage: "openPath [<PATH>]", description: "Open a Canvas document in <PATH>",
        arguments: [{ name: "PATH", type: "ref", optional: true, summary:
          "One absolute path or `file:` URL; omit it to open a blank drawing" }],
        examples: ["vb-shell app call canvas openPath /home/user/Drawings/plan.canvas",
          "vb-shell app call canvas openPath"]
      },
      "new": { usage: "new", description: "Open Canvas with a blank drawing",
        arguments: [], examples: ["vb-shell app call canvas new"] },
      status: { usage: "status", description: "Canvas status",
        arguments: [], examples: ["vb-shell app call canvas status"] }
    },
    paint: {
      "new": { usage: "new", description: "Open Paint with a blank canvas",
        arguments: [], examples: ["vb-shell app call paint new"] },
      status: { usage: "status", description: "Paint status",
        arguments: [], examples: ["vb-shell app call paint status"] }
    },
    textEditor: {
      openPath: {
        usage: "openPath [<PATH>]", description: "Open a text file in <PATH>",
        arguments: [{ name: "PATH", type: "ref", optional: true, summary:
          "One absolute path or `file:` URL; omit it to open a blank document" }],
        examples: ["vb-shell app call textEditor openPath /home/user/notes.txt",
          "vb-shell app call textEditor openPath"]
      },
      "new": { usage: "new", description: "Open Text Editor with a blank document",
        arguments: [], examples: ["vb-shell app call textEditor new"] },
      status: { usage: "status", description: "Text Editor status",
        arguments: [], examples: ["vb-shell app call textEditor status"] }
    },
    fileManager: {
      openPath: {
        usage: "openPath [<PATH>]", description: "Open a folder or reveal a file in <PATH>",
        arguments: [{ name: "PATH", type: "ref", optional: true, summary:
          "One absolute path, `file:` URL or `trash:`; omit it to reopen the last folder" }],
        examples: ["vb-shell app call fileManager openPath /home/user/Documents",
          "vb-shell app call fileManager openPath /home/user/Pictures/photo.png",
          "vb-shell app call fileManager openPath trash:",
          "vb-shell app call fileManager openPath"]
      },
      status: { usage: "status", description: "File Manager status",
        arguments: [], examples: ["vb-shell app call fileManager status"] }
    }
  })

  // Notes and page-level examples are static prose: describing an app never
  // demands a controller, loads a plugin or opens a window.
  readonly property var _callHelpProse: ({
    audioSettings: {
      notes: ["Valid tab ids are: apps, devices, recording, equalizer, configuration, graph"],
      examples: ["vb-shell app call audioSettings openTab configuration",
        "vb-shell app call audioSettings selectTab devices",
        "vb-shell app call audioSettings status"]
    },
    mediaPlayer: {
      notes: [],
      examples: ["vb-shell app call mediaPlayer openPath /home/user/Pictures/my-image.png",
        "vb-shell app call mediaPlayer status"]
    },
    canvas: {
      notes: ["Canvas documents are plain JSON with format 'vibranium.canvas' and version 1; every position, size and binding is written out"],
      examples: ["vb-shell app call canvas openPath /home/user/Drawings/plan.canvas",
        "vb-shell app call canvas new", "vb-shell app call canvas status"]
    },
    paint: {
      notes: ["A new drawing is sized to the largest connected monitor; Paint saves PNG, JPEG, WebP or PPM"],
      examples: ["vb-shell app call paint new", "vb-shell app call paint status"]
    },
    textEditor: {
      notes: ["Text Editor stores UTF-8 text with LF line endings and remembers its line-number, status-bar, wrap, zoom and appearance choices"],
      examples: ["vb-shell app call textEditor openPath /home/user/notes.txt",
        "vb-shell app call textEditor new", "vb-shell app call textEditor status"]
    },
    fileManager: {
      notes: ["The file manager keeps its last folder and view in shell state; the native backend is installed by vb-update"],
      examples: ["vb-shell app call fileManager openPath /home/user/Documents",
        "vb-shell app call fileManager openPath", "vb-shell app call fileManager status"]
    }
  })

  Component.onCompleted: {
    Registry.offer("app", {
      title: "Apps",
      description: "Manage Vibranium's Quickshell apps",
      verbNames: Catalog.topLevelVerbs("app")
    })
    Registry.register("app", root)
    IpcRouter.register("app", root, {
      "app.list": function () { return root._list() },
      "app.open": function (a) { return root._open(a.ID) },
      "app.close": function (a) { return root._close(a.ID) },
      "app.kill": function (a) { return root._kill(a.ID) },
      "app.toggle": function (a) { return root._toggle(a.ID) },
      "app.call.list": function (a) { return root._callList(a.ID) },
      "app.call.mediaPlayer.openPath": function (a) { return root._openPath(a.PATH) },
      "app.call.canvas.openPath": function (a) { return root._openCanvasPath(a.PATH) },
      "app.call.canvas.new": function () { return root._newCanvas() },
      "app.call.audioSettings.openTab": function (a) { return root._openTab(a.TAB) },
      "app.call.audioSettings.selectTab": function (a) { return root._selectTab(a.TAB) },
      "app.call.audioSettings.status": function () { return root._appStatus("audioSettings") },
      "app.call.mediaPlayer.status": function () { return root._appStatus("mediaPlayer") },
      "app.call.canvas.status": function () { return root._appStatus("canvas") },
      "app.call.paint.new": function () { return root._newPaint() },
      "app.call.paint.status": function () { return root._appStatus("paint") },
      "app.call.textEditor.openPath": function (a) { return root._openTextEditorPath(a.PATH) },
      "app.call.textEditor.new": function () { return root._newTextEditor() },
      "app.call.textEditor.status": function () { return root._appStatus("textEditor") },
      "app.call.fileManager.openPath": function (a) { return root._openFileManagerPath(a.PATH) },
      "app.call.fileManager.status": function () { return root._appStatus("fileManager") },
      "app.status": function () { return root._status() },
      "app.ping": function () { return root._pong() }
    }, root._describeApp)
  }
  Component.onDestruction: {
    IpcRouter.unregister("app", root)
    Registry.unregister("app")
  }

  // Gateway owners answer complete v1 frames: typed data, never a human
  // reply to parse. Errors carry only a code and a fixed message.
  function _ok(data, format) { return Protocol.ok(data, format) }
  function _error(code, message) { return Protocol.error(code, message) }

  // The table row an id names, or null when no row claims it. Case-sensitive:
  // a padded or differently cased name is a typo rather than an app.
  function _row(id) {
    if (typeof id !== "string") return null
    for (let i = 0; i < root.apps.length; i++) {
      if (root.apps[i].id === id) return root.apps[i]
    }
    return null
  }

  function _registered(id) {
    return Registry.registeredIds().indexOf(id) !== -1
  }

  function _visible(id) {
    return root._registered(id) && Registry.get(id, "visible") === true
  }

  function _call(id, method) {
    const argv = [id, method].concat(Array.prototype.slice.call(arguments, 2))
    return Registry.call.apply(Registry, argv)
  }

  // `app list` reads the host table and each facade's visibility projection.
  // A facade that is not registered yet is not open, and neither controller
  // is demanded to answer a discovery.
  function _list() {
    const rows = []
    for (let i = 0; i < root.apps.length; i++) {
      const app = root.apps[i]
      rows.push({
        id: app.id,
        name: app.title,
        description: app.description,
        open: root._visible(app.id)
      })
    }
    return _ok(rows, { kind: "table", columns: [
      { key: "id", heading: "ID" },
      { key: "name", heading: "Name" },
      { key: "description", heading: "Description" },
      { key: "open", heading: "Open" }
    ] })
  }

  // `app open` presents: a closed app is shown, an open one is focused.
  // Success is silent; only a refusal is reported.
  function _open(id) {
    if (root._row(id) === null) return _error("not-found", "unknown app")
    if (!root._registered(id)) return _error("unavailable", "app facade not registered")
    const answer = root._call(id, "present")
    if (answer !== true) return _error("unavailable", "app refused to present")
    return _ok()
  }

  // Validate every id before the first hide, dedupe in order, then hide at
  // most once per app. Closing when nothing is open is a silent no-op.
  // A facade can require confirmation before closing.
  function _close(ids) {
    const list = Array.isArray(ids) ? ids : [ids]
    const wanted = []
    for (let i = 0; i < list.length; i++) {
      if (root._row(list[i]) === null) return _error("not-found", "unknown app")
      if (wanted.indexOf(list[i]) === -1) wanted.push(list[i])
    }
    let open = 0
    for (let i = 0; i < wanted.length; i++) {
      if (!root._visible(wanted[i])) continue
      open++
    }
    if (open === 0) return _ok()
    for (let i = 0; i < wanted.length; i++) {
      if (!root._registered(wanted[i])) continue
      const row = root._row(wanted[i])
      root._call(wanted[i], row.closeVerb || "hide")
    }
    return _ok()
  }

  // `app kill` uses each facade's hide verb. Document apps can discard
  // unsaved edits there. File Manager still guards in-flight file writes.
  function _kill(id) {
    if (root._row(id) === null) return _error("not-found", "unknown app")
    if (!root._visible(id)) return _ok()
    root._call(id, "hide")
    return _ok()
  }

  // One id. Success is silent; read the app's own status for the resulting
  // open state.
  function _toggle(id) {
    if (root._row(id) === null) return _error("not-found", "unknown app")
    if (!root._registered(id)) return _error("unavailable", "app facade not registered")
    const open = root._visible(id)
    const row = root._row(id)
    const answer = open ? root._call(id, row.closeVerb || "hide")
      : root._call(id, "present")
    // A close verb can complete immediately or put up a document prompt.
    const ok = open ? answer === undefined || typeof answer === "boolean" : answer === true
    if (!ok) return _error("unavailable", "app refused to toggle")
    return _ok()
  }

  // The canonical help descriptor for one app. Both `app call list <ID>`
  // (a help-kind data reply) and `app call <ID> help` (a describe reply) use
  // this one builder, so the two spellings stay byte-identical.
  function _callHelp(id) {
    const app = root._row(id)
    const spec = root._callSpec[id]
    const prose = root._callHelpProse[id]
    if (!app || !spec || !prose) return null
    const commands = []
    for (let i = 0; i < app.verbs.length; i++) {
      const verb = app.verbs[i]
      const v = spec[verb]
      commands.push({
        id: "app.call." + id + "." + verb,
        usage: v.usage,
        summary: v.description,
        literalSummary: v.literalSummary === true,
        arguments: JSON.parse(JSON.stringify(v.arguments || [])),
        examples: (v.examples || []).slice()
      })
    }
    return {
      usage: "vb-shell app call " + id,
      summary: app.helpSummary,
      arguments: [],
      options: [],
      commands: commands,
      notes: prose.notes.slice(),
      examples: prose.examples.slice()
    }
  }

  // Describe-only seam. It reads the allowlist table above; no facade is
  // demanded, no controller is leased and no window is opened to answer.
  function _describeApp(rest) {
    if (!rest || rest.length !== 2 || rest[0] !== "call") return null
    return root._callHelp(rest[1])
  }

  function _callList(id) {
    const help = root._callHelp(id)
    if (!help) return _error("not-found", "unknown app")
    return _ok(help, { kind: "help" })
  }

  // Path validation reuses the facade's own `_asUrl` wrapper; it demands no
  // controller and constructs no window on a refused path. Success is silent.
  function _openPath(path) {
    if (!root._registered("mediaPlayer")) return _error("unavailable", "player facade not registered")
    // The desktop entry passes `%f`, which expands to nothing when the app is
    // launched from the menu. No path is not an error: it is the welcome
    // screen, reached through the same present verb `app open` uses.
    if (path === undefined || path === null || String(path).trim() === "")
      return root._open("mediaPlayer")
    const url = root._call("mediaPlayer", "asUrl", path)
    if (typeof url !== "string" || url === "") return _error("invalid-argument", "absolute path or file: URL required")
    const answer = root._call("mediaPlayer", "openPath", path)
    if (!answer || typeof answer !== "object") return _error("unavailable", "media player did not accept the path")
    if (answer.error === "unavailable") return _error("unavailable", "media player unavailable")
    if (answer.error) return _error("refused", "media player refused the path")
    return _ok()
  }

  function _openCanvasPath(path) {
    if (!root.canvasFacadeReady || !root._registered("canvas"))
      return _error("unavailable", "canvas facade not registered")
    if (path === undefined || path === null || String(path).trim() === "")
      return root._open("canvas")
    const answer = root._call("canvas", "openPath", path)
    if (!answer || typeof answer !== "object")
      return _error("unavailable", "canvas did not accept the path")
    if (answer.error === "invalid-argument")
      return _error("invalid-argument", "absolute path or file: URL required")
    if (answer.error) return _error("unavailable", "canvas unavailable")
    return _ok()
  }

  function _newCanvas() {
    if (!root.canvasFacadeReady || !root._registered("canvas"))
      return _error("unavailable", "canvas facade not registered")
    if (root._call("canvas", "newDocument") !== true)
      return _error("unavailable", "canvas refused to open")
    return _ok()
  }

  function _newPaint() {
    if (!root.paintFacadeReady || !root._registered("paint"))
      return _error("unavailable", "paint facade not registered")
    if (root._call("paint", "newDocument") !== true)
      return _error("unavailable", "paint refused to open")
    return _ok()
  }

  function _openTextEditorPath(path) {
    if (!root.textEditorFacadeReady || !root._registered("textEditor"))
      return _error("unavailable", "text editor facade not registered")
    if (path === undefined || path === null || String(path).trim() === "")
      return root._open("textEditor")
    const answer = root._call("textEditor", "openPath", path)
    if (!answer || typeof answer !== "object")
      return _error("unavailable", "text editor did not accept the path")
    if (answer.error === "invalid-argument")
      return _error("invalid-argument", "absolute path or file: URL required")
    if (answer.error) return _error("unavailable", "text editor unavailable")
    return _ok()
  }

  function _newTextEditor() {
    if (!root.textEditorFacadeReady || !root._registered("textEditor"))
      return _error("unavailable", "text editor facade not registered")
    if (root._call("textEditor", "newDocument") !== true)
      return _error("unavailable", "text editor refused to open")
    return _ok()
  }

  function _openFileManagerPath(path) {
    if (!root.fileManagerFacadeReady || !root._registered("fileManager"))
      return _error("unavailable", "file manager facade not registered")
    if (path === undefined || path === null || String(path).trim() === "")
      return root._open("fileManager")
    const answer = root._call("fileManager", "openPath", path)
    if (!answer || typeof answer !== "object")
      return _error("unavailable", "file manager did not accept the path")
    if (answer.error === "invalid-argument")
      return _error("invalid-argument", "absolute path, file: URL or trash: required")
    if (answer.error) return _error("unavailable", "file manager unavailable")
    return _ok()
  }

  function _openTab(tab) {
    if (!root._registered("audioSettings")) return _error("unavailable", "audio settings facade not registered")
    const answer = root._call("audioSettings", "openTab", tab)
    if (answer !== true) return _error("invalid-argument", "unknown audio settings tab")
    return _ok()
  }

  function _selectTab(tab) {
    if (!root._visible("audioSettings")) return _error("unavailable", "Audio Settings is not open")
    if (root._call("audioSettings", "selectTab", tab) !== true) {
      return _error("invalid-argument", "unknown audio settings tab")
    }
    return _ok()
  }

  // The facade already projects a status object as JSON. No controller is
  // demanded: a facade that has never been used still answers its own state.
  function _appStatus(id) {
    if (root._row(id) === null) return _error("not-found", "unknown app")
    if (!root._registered(id)) return _error("unavailable", "app facade not registered")
    const text = root._call(id, "status")
    if (typeof text !== "string") return _error("unavailable", "app has no status projection")
    try {
      return _ok(JSON.parse(text), { kind: "record" })
    } catch (e) {
      return _error("internal", "unreadable status")
    }
  }

  // Root status reports the list fields plus readiness, not a positional
  // app name.
  function _status() {
    const rows = []
    for (let i = 0; i < root.apps.length; i++) {
      const app = root.apps[i]
      rows.push({
        id: app.id,
        name: app.title,
        description: app.description,
        open: root._visible(app.id),
        ready: root._registered(app.id)
      })
    }
    return _ok({
      unit: root.tag,
      apps: rows,
      live: Registry.registeredIds().filter(function (id) { return root._row(id) !== null })
    }, { kind: "record" })
  }

  function _pong() { return _ok("pong", { kind: "text" }) }
}
