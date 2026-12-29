pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import "Model.js" as Model
import "../../common/security/SecretOwnership.js" as SecretOwnership
import Vibranium.Common.Core 1.0

// Standalone, non-singleton projection facade over the pass store's five
// facts. It owns the two dynamic menu pages, the row-id provider table, the
// flow/confirm verbs and the one credential exit path, and it imports no
// feature panel or compositor window type. Production Pass wires the real
// Menu/SecretStore/Exec sinks; component tests inject recording sinks.
//
// "One state, many derivations": the controller writes entries, allDirs,
// gitReady, passBinary and initialized. Everything on screen is a function
// of those five values, recomputed on a single deferred publish edge.
Item {
  id: root
  width: 0
  height: 0

  readonly property string tag: "pass"
  readonly property string unitId: "pass"
  readonly property string menuPage: "pass-menu"
  readonly property string vaultPage: "pass-vault"

  // --- injected sinks ------------------------------------------------------
  // menuSink: buildDynamicPage(id, title, width, items, opts),
  //           injectPage(page, api, index), jumpTo(page, row),
  //           resetFlow(item), optional panel / frame.
  // secretSink: feed(handle, sink), drop(handle), notify(summary, body).
  // storeSink: moveEntry, createFolder, insertEntry, generateEntry,
  //            requestDelete.
  property var menuSink: null
  property var secretSink: null
  property var storeSink: null
  property var clipboardCommand: ["wl-copy", "--sensitive", "--type", "text/plain"]

  // --- the five facts ------------------------------------------------------
  property var entries: []
  property var allDirs: []
  property bool gitReady: false
  property string passBinary: "unknown"
  property bool initialized: false

  readonly property var pageFacts: ({
    entries: root.entries,
    allDirs: root.allDirs,
    gitReady: root.gitReady,
    passBinary: root.passBinary,
    initialized: root.initialized
  })

  property bool _publishArmed: false
  property bool _forcePublish: false
  property string _lastPublishSig: ""
  property int publishCount: 0
  onPageFactsChanged: root._schedulePublish()

  // Republishing rebuilds every nested row and its search index. A fact
  // change that leaves the projection identical (a probe or a refresh with
  // no store change) must not pay that cost on the UI thread.
  function _publishSig() {
    const paths = root.entries.map(e => e && e.path ? e.path : "").join(",")
    return [root.passBinary, root.initialized, root.gitReady, paths,
      root.allDirs.join(",")].join("|")
  }

  // --- credential transport ------------------------------------------------
  // The one exit path for a decrypted value, and the only Process this object
  // holds. The controller never sees the clipboard child and the child never
  // sees a plaintext QML property: the value moves from SecretStore straight
  // into its stdin. The clipboard takes flags in argv and reads bytes on
  // stdin, so the secret is absent from /proc/<pid>/cmdline, from history and
  // from every notification. The write channel closes on the feed edge because
  // wl-copy claims the selection only after stdin reaches EOF.
  property var _secretHandles: []
  property string _copyError: ""

  signal copyStarted(string handle, var command)
  signal stdinClosed()
  signal copyFinished(string handle, string error)

  function copySecret(handle) {
    const key = String(handle || "")
    if (key === "" || copyProc.running) return false
    copyProc._handle = key
    copyProc._sink = () => {
      if (root.secretSink && typeof root.secretSink.feed === "function")
        return root.secretSink.feed(key, v => copyProc.write(v))
      return false
    }
    copyProc._fed = false
    copyProc.stdinEnabled = true
    copyProc.command = root.clipboardCommand.slice()
    root._secretHandles = root._secretHandles.concat([key])
    root._copyError = ""
    root.copyStarted(key, copyProc.command)
    copyProc.running = true
    copyTimeout.restart()
    idleRelease.restart()
    return true
  }
  function copyIdle() { return !copyProc.running }
  function _untrackSecret(handle) {
    root._secretHandles = SecretOwnership.untrack(root._secretHandles, handle)
  }
  function _forgetSecret(handle) {
    root._secretHandles = SecretOwnership.forget(root.secretSink || {}, root._secretHandles, handle)
  }
  function _releaseSecrets() {
    root._secretHandles = SecretOwnership.releaseAll(root.secretSink || {}, root._secretHandles)
  }
  function _notify(summary, body) {
    if (root.secretSink && typeof root.secretSink.notify === "function")
      root.secretSink.notify(summary, body)
  }

  Process {
    id: copyProc
    property var _sink: null
    property string _handle: ""
    property bool _fed: false
    stdinEnabled: false
    running: false
    stdout: StdioCollector {}
    stderr: StdioCollector {}
    onStarted: root._feedCopyStdin()
    onExited: {
      copyTimeout.stop()
      copyProc._sink = null
      const done = copyProc._handle
      root._forgetSecret(done)
      copyProc._handle = ""
      root.copyFinished(done, "")
    }
  }
  // onStarted is the only feed edge: Process publishes it for every child
  // that reaches exec, so there is no readiness guess here.
  Timer {
    id: copyTimeout
    interval: 5000
    repeat: false
    onTriggered: {
      if (copyProc.running) copyProc.running = false
      copyProc._sink = null
      root._forgetSecret(copyProc._handle)
      const failed = copyProc._handle
      copyProc._handle = ""
      root._copyError = "copy timed out"
      root._notify("Password Manager", "Copy timed out")
      root.copyFinished(failed, root._copyError)
    }
  }
  function _feedCopyStdin() {
    if (copyProc._fed || !copyProc.running) return
    const sink = copyProc._sink
    if (typeof sink !== "function") return
    copyProc._fed = true
    let ok = false
    try { ok = sink() !== false } catch (ignored) { }
    root._untrackSecret(copyProc._handle)
    copyProc.stdinEnabled = false
    root.stdinClosed()
    if (!ok) {
      const failed = copyProc._handle
      copyProc.running = false
      copyProc._sink = null
      copyProc._handle = ""
      root._copyError = "copy failed"
      root._notify("Password Manager", "Copy failed")
      root.copyFinished(failed, root._copyError)
    }
  }

  // --- page publication ----------------------------------------------------
  // One deferred edge, armed by the fact binding, by a summon and by a
  // container drop. There is no "tries" counter and no readiness timer: a
  // later edge simply supplies the newest derivation again.
  function _schedulePublish() {
    if (root._publishArmed) return
    root._publishArmed = true
    Qt.callLater(root._publish)
  }

  property var _landing: null
  property bool _summonLanding: false

  // One resolver for every Pass row. The menu asks for a surface by row id;
  // no per-row ProviderHost claim is needed, so a store change no longer
  // copies the frozen provider table hundreds of times on the UI thread.
  function _surfaceForId(id) {
    const key = String(id || "")
    if (key.indexOf("pass:") !== 0) return null
    if (key.indexOf("pass:create-folder:") === 0
      || key.indexOf("pass:create-file:") === 0
      || key.indexOf("pass:rename:") === 0
      || key.indexOf("pass:move:") === 0) {
      return {
        runFlow: (it, vals) => root._runFlow(it, vals),
        forget: value => root._forgetPath(String(value || ""))
      }
    }
    if (key.indexOf("pass:delete:") === 0) {
      return {
        iconAccent: () => "red",
        runConfirm: it => root._deletePath(String(it.value || "")),
        forget: value => root._forgetPath(String(value || ""))
      }
    }
    if (key.indexOf("pass:dir:") === 0) {
      return { forget: value => root._forgetPath(String(value || "")) }
    }
    return null
  }

  function _publish() {
    if (!root._publishArmed) return
    root._publishArmed = false
    if (!root.menuSink || typeof root.menuSink.injectPage !== "function") return
    const forced = root._forcePublish || root._summonLanding || root._landing !== null
    root._forcePublish = false
    const sig = root._publishSig()
    if (!forced && sig === root._lastPublishSig) return
    root._lastPublishSig = sig
    root.publishCount++

    const menuItems = root._menuRows()
    const vaultItems = root._vaultRows()
    // The page API is re-supplied on every inject: a container reload drops
    // the dynamic API table along with the pages.
    const api = {
      forget: value => root._forgetPath(String(value || "")),
      provider: id => root._surfaceForId(id)
    }
    // The vault can hold far more rows than the panel's default ceiling; a
    // tall page ceiling keeps the last row visible instead of cropping it.
    const pageOpts = { maxHeight: 1100 }
    // Pass is a standalone menu that reuses the shared primitives. Its rows
    // stay out of the global index, so typing narrows this vault only.
    root.menuSink.injectPage(
      root.menuSink.buildDynamicPage(root.menuPage, "Password manager", 0, menuItems, pageOpts),
      api, false)
    root.menuSink.injectPage(
      root.menuSink.buildDynamicPage(root.vaultPage, "Vault", 0, vaultItems, pageOpts),
      api, false)

    if (root._summonLanding) {
      root._summonLanding = false
      root.menuSink.jumpTo(root.menuPage, 0)
      return
    }
    if (root._landing !== null) {
      const landing = root._landing
      root._landing = null
      root._releaseFocusLanding(landing)
    }
    const settlePanel = root.menuSink.panel
    if (settlePanel && typeof settlePanel.whenSettled === "function")
      settlePanel.whenSettled(() => root._settlePassChrome())
  }

  // A landing is released on the page's real settled edge. The waiter's guard
  // reads the live page, so a slow rescan holds it instead of being guessed by
  // a timer, and a stale intent is retired by replacing _landing before it is
  // ever published.
  function _releaseFocusLanding(landing) {
    const menu = root.menuSink
    const panel = menu && menu.panel
    if (!panel || !panel.listView || !Array.isArray(landing.chain) || landing.chain.length === 0) return
    if (landing.closeGroup) {
      const group = menu.itemByUid(landing.closeGroup)
      if (group) {
        menu.setExpanded(group, false)
        Qt.callLater(() => menu.slotCloseFinished(group))
      }
    }
    if (landing.flowUid) {
      const flowUid = landing.flowUid
      const flowItem = menu.itemByUid(flowUid)
      if (flowItem && menu.isExpanded(flowItem)) menu.setExpanded(flowItem, false)
      Qt.callLater(() => menu.slotCloseFinished({ uid: flowUid }))
    }
    if (!menu.frame || menu.frame.id !== landing.page) menu.jumpTo(landing.page, 0)
    const ready = () => menu.frame && menu.frame.id === landing.page
    const chain = landing.chain
    const gone = landing.waitGone || ""
    const present = () => ready() && (gone === "" || !menu.itemByUid(gone))
      && !!menu.itemByUid(chain[chain.length - 1])
    panel.whenSettled(() => {
      if (!ready()) return
      const idx = menu.visibleIndexOfUid(landing.page, chain[0])
      if (idx < 0) return
      const list = panel.listView
      list.landIndex(idx)
      const ancestors = []
      for (let i = 0; i + 1 < chain.length; i++) {
        const it = menu.itemByUid(chain[i])
        if (it) ancestors.push(it)
      }
      if (ancestors.length > 0) menu.setExpandedBatch(ancestors, true)
      Qt.callLater(() => {
        if (!ready()) return
        const at = menu.visibleIndexOfUid(landing.page, chain[0])
        if (at < 0) return
        const list2 = panel.listView
        let r = list2.itemAtIndex(at)
        for (let i = 0; i + 1 < chain.length && r; i++) {
          const kids = r.groupChildren || []
          let found = -1
          for (let j = 0; j < kids.length; j++) {
            if (kids[j] && kids[j].uid === chain[i + 1]) { found = j; break }
          }
          if (found < 0) break
          r.childIndex = found
          r = r._focusedChildRow ? r._focusedChildRow() : null
        }
        list2.landIndex(at)
        panel.whenSettled(() => {
          if (!ready()) return
          const at2 = menu.visibleIndexOfUid(landing.page, chain[0])
          if (at2 < 0) return
          panel.listView.landIndex(at2)
          panel.listView.autoRevealIndex = at2
          panel.whenSettled(() => {
            root._settlePassChrome()
          }, () => {
            const ok = ready() && panel.listView && !panel.listView.moving
            return ok
          })
        }, ready)
      })
    }, present)
  }

  // A uid is pageId + "#" + uidKey(id), and a nested child's key carries
  // every ancestor's key as a "/" prefix (MenuPage.normalizeChildren).
  function _uidFor(id) {
    const key = String(id || "").replace(/[#:]/g, "-").replace(/[\x00-\x1f\x7f]/g, "-")
    return root.vaultPage + "#" + key
  }
  function _createGroupUid(dir) {
    if (dir === "" || dir === "root") return root._uidFor(Model.rowId("create-group", "root"))
    const parts = String(dir).split("/").filter(p => p !== "")
    let prefix = ""
    for (let i = 0; i < parts.length; i++) {
      const key = String(Model.rowId("dir", parts.slice(0, i + 1).join("/")))
        .replace(/[#:]/g, "-").replace(/[\x00-\x1f\x7f]/g, "-")
      prefix = prefix ? prefix + "/" + key : key
    }
    const leaf = String(Model.rowId("create-group", dir))
      .replace(/[#:]/g, "-").replace(/[\x00-\x1f\x7f]/g, "-")
    return root.vaultPage + "#" + prefix + "/" + leaf
  }

  function _chainFor(path, isDir) {
    const parts = String(path || "").split("/").filter(p => p !== "")
    const chain = []
    let prefix = ""
    const dirCount = isDir ? parts.length : Math.max(0, parts.length - 1)
    for (let i = 0; i < dirCount; i++) {
      const key = (prefix ? prefix + "/" : "")
        + String(Model.rowId("dir", parts.slice(0, i + 1).join("/")))
          .replace(/[#:]/g, "-").replace(/[\x00-\x1f\x7f]/g, "-")
      chain.push(root.vaultPage + "#" + key)
      prefix = key
    }
    if (!isDir) {
      const leaf = String(Model.rowId("file", String(path || "")))
        .replace(/[#:]/g, "-").replace(/[\x00-\x1f\x7f]/g, "-")
      chain.push(root.vaultPage + "#" + (prefix ? prefix + "/" : "") + leaf)
    }
    return chain
  }
  function _landOn(path, isDir, closeGroup, flowUid) {
    root._landing = {
      page: root.vaultPage,
      chain: root._chainFor(path, isDir),
      closeGroup: closeGroup || "",
      flowUid: flowUid || ""
    }
    root._schedulePublish()
  }

  // --- composition: pass-menu ----------------------------------------------
  function _warning(id, text) {
    return {
      type: "expandable", id: id, label: "Password manager unavailable",
      warning: text, desc: text, infoOnly: true, enabled: false
    }
  }

  function _menuRows() {
    if (root.passBinary !== "present")
      return [root._warning("pass:warning", "The pass package is not installed")]
    const rows = [{
      type: "submenu",
      id: "pass:browse",
      label: "Browse vault",
      sub: Model.countWord(root.entries.length, "entry", "entries"),
      icon: "file-folders",
      page: root.vaultPage
    }]
    if (root.gitReady) {
      rows.push({
        type: "group",
        id: "pass:git",
        label: "Git operations",
        sub: "origin configured",
        icon: "git",
        children: [
          { type: "action", id: "pass:push", label: "Push to remote", sub: "upload commits to origin", icon: "git", call: "pass push" },
          { type: "action", id: "pass:pull", label: "Pull from remote", sub: "fetch and rebase from origin", icon: "git", call: "pass pull" }
        ]
      })
    }
    return rows
  }

  // --- composition: pass-vault ---------------------------------------------
  function _createRows(dir) {
    const suffix = dir === "" ? "root" : dir
    return [{
      type: "group",
      id: Model.rowId("create-group", suffix),
      label: dir === "" ? "Create" : "Create here",
      sub: "Create files & folder",
      icon: "file",
      children: [
        {
          type: "select", id: Model.rowId("create-folder", suffix),
          label: "Folder", icon: "file-folder",
          marker: false, hideValue: true, keepOpen: true,
          flow: [
            { kind: "text", placeholder: "Folder name or path", required: true, sub: "Create here", subAccent: "Folder name..." }
          ]
        },
        {
          type: "select", id: Model.rowId("create-file", suffix),
          label: "File", icon: "file",
          marker: false, hideValue: true, keepOpen: true,
          flow: [
            { kind: "text", placeholder: "Entry name or path", required: true, sub: "Create here", subAccent: "Entry name..." },
            {
              kind: "select", sub: "Create here", subAccent: "Password source...",
              options: [
                { label: "Generate a password", value: "generate", icon: "update" },
                { label: "Enter a password", value: "enter", icon: "pencil" }
              ]
            },
            {
              kind: "text", placeholder: "Password", sub: "Create here",
              subAccent: "Type the secret...", sensitive: true,
              skipUnless: "enter"
            }
          ]
        }
      ]
    }]
  }

  function _fileRows(path) {
    return [
      { type: "text", id: Model.rowId("rename", path), value: path, label: "Rename", icon: "pencil", hideValue: true,
        placeholder: "New name or path", flow: [
          { kind: "text", placeholder: "New name or path" }
        ] },
      { type: "action", id: Model.rowId("copy", path), value: path, label: "Copy", icon: "copy",
        call: "pass copy %v", hideValue: true, keepOpen: true },
      { type: "select", id: Model.rowId("move", path), value: path, label: "Move", icon: "arrow-corner",
        marker: false, hideValue: true, keepOpen: true,
        flow: [
          { kind: "select", options: root._moveOptions() }
        ] },
      { type: "action", id: Model.rowId("edit", path), value: path, label: "Edit", icon: "tui",
        call: "pass edit %v", hideValue: true },
      { type: "action", id: Model.rowId("delete", path), value: path, label: "Delete", icon: "remove", iconColor: "red", hideValue: true,
        confirm: {
          stages: 2,
          hint: "Press <b>Enter</b> again to delete this password",
          armed: "<b><u>Press again to confirm delete</u></b>",
          label: "Delete"
        } }
    ]
  }

  function _moveOptions() {
    const opts = [{ label: "Vault root", value: "", icon: "file-folders" }]
    const dirs = root.allDirs
    for (let i = 0; i < dirs.length; i++)
      opts.push({ label: dirs[i], value: dirs[i], icon: "file-folder" })
    return opts
  }

  function _folderRow(dir) {
    const ch = Model.childrenOf(root.entries, dir, root.allDirs)
    const children = [root._createRows(dir)[0]]
    if (ch.dirs.length > 0 || ch.files.length > 0)
      children.push({
        type: "separator",
        id: Model.rowId("sep", dir),
        sepHeight: 22
      })
    for (let i = 0; i < ch.dirs.length; i++) {
      const sub = dir === "" ? ch.dirs[i] : dir + "/" + ch.dirs[i]
      children.push(root._folderRow(sub))
    }
    for (let i = 0; i < ch.files.length; i++)
      children.push(root._fileGroupRow(ch.files[i]))
    return {
      type: "group",
      id: Model.rowId("dir", dir),
      label: dir.substring(dir.lastIndexOf("/") + 1),
      sub: Model.folderSubtitle(root.entries, root.allDirs, dir),
      icon: "file-folder",
      delCommand: "@forget",
      value: dir,
      children: children
    }
  }

  function _vaultRows() {
    if (root.passBinary !== "present")
      return [root._warning("pass:vault-warning", "The pass package is not installed")]
    const rows = root._createRows("")
    rows.push({ type: "separator", id: "pass:sep", sepHeight: 22 })
    const ch = Model.childrenOf(root.entries, "", root.allDirs)
    for (let i = 0; i < ch.dirs.length; i++) rows.push(root._folderRow(ch.dirs[i]))
    for (let i = 0; i < ch.files.length; i++)
      rows.push(root._fileGroupRow(ch.files[i]))
    return rows
  }

  function _fileGroupRow(file) {
    return {
      type: "group",
      id: Model.rowId("file", file.path),
      label: file.name,
      icon: "lock",
      value: file.path,
      hideValue: true,
      delCommand: "@forget",
      children: root._fileRows(file.path)
    }
  }

  // --- flow / confirm verbs ------------------------------------------------
  function _finishFlow(item, ok) {
    if (ok && item && item.uid && root.menuSink && typeof root.menuSink.resetFlow === "function")
      root.menuSink.resetFlow({ uid: item.uid })
    return ok
  }

  function _runFlow(item, values) {
    if (!item) return false
    const id = String(item.id || "")
    const v0 = String(values && values["0"] !== undefined ? values["0"] : "").trim()
    const v1 = String(values && values["1"] !== undefined ? values["1"] : "")
    const v2 = String(values && values["2"] !== undefined ? values["2"] : "")
    if (v0 === "undefined" || v0 === "null") return true
    if ((id.indexOf("pass:create-folder:") === 0
      || id.indexOf("pass:create-file:") === 0) && v0 === "") return true
    if (id.indexOf("pass:rename:") === 0) {
      if (!Model.validPath(v0)) {
        root._notify("Password Manager", "Invalid name")
        return true
      }
      const from = String(item.value || "")
      root._landOn(v0, false, "")
      return root._finishFlow(item, root._storeVerb("moveEntry", from, v0))
    }
    if (id.indexOf("pass:move:") === 0) {
      const from = String(item.value || "")
      const base = from.substring(from.lastIndexOf("/") + 1)
      const to = v0 === "" ? base : v0 + "/" + base
      root._landOn(to, false, "")
      return root._finishFlow(item, root._storeVerb("moveEntry", from, to))
    }
    if (id.indexOf("pass:create-folder:") === 0) {
      const rawDir = id.substring("pass:create-folder:".length)
      const dir = rawDir === "root" ? "" : rawDir
      const full = dir === "" ? v0 : dir + "/" + v0
      if (!Model.validPath(full)) {
        root._notify("Password Manager", "Invalid folder name")
        return true
      }
      const group = root._createGroupUid(dir)
      root._landOn(full, true, group, item.uid)
      return root._finishFlow(item, root._storeVerb("createFolder", full))
    }
    if (id.indexOf("pass:create-file:") === 0) {
      const rawDir = id.substring("pass:create-file:".length)
      const dir = rawDir === "root" ? "" : rawDir
      const full = dir === "" ? v0 : dir + "/" + v0
      if (!Model.validPath(full)) {
        root._notify("Password Manager", "Invalid entry name")
        return true
      }
      const group = root._createGroupUid(dir)
      root._landOn(full, false, group, item.uid)
      const ok = v1 === "enter"
        ? root._storeVerb("insertEntry", full, v2, true)
        : root._storeVerb("generateEntry", full, true)
      return root._finishFlow(item, ok)
    }
    return false
  }

  function _storeVerb(name, a, b, c) {
    const s = root.storeSink
    if (!s || typeof s[name] !== "function") return false
    if (c !== undefined) return s[name](a, b, c) === true
    if (b !== undefined) return s[name](a, b) === true
    return s[name](a) === true
  }

  function _deletePath(path) {
    const p = String(path || "")
    if (p === "") return false
    const focus = Model.neighbourAfter(root.entries, root.allDirs, p)
    if (!root._storeVerb("requestDelete", p)) return false
    const isDir = root.allDirs.indexOf(p) !== -1
    const waitGone = root._uidFor(Model.rowId(isDir ? "dir" : "file", p))
    if (focus === "") {
      root._landing = {
        page: root.vaultPage,
        chain: [root._uidFor(Model.rowId("create-group", "root"))],
        closeGroup: "",
        waitGone: waitGone
      }
    } else {
      const neighbourIsDir = focus.indexOf("pass:dir:") === 0
      const target = focus.replace(/^pass:(dir|file):/, "")
      root._landing = {
        page: root.vaultPage,
        chain: root._chainFor(target, neighbourIsDir),
        closeGroup: neighbourIsDir ? root._createGroupUid(target) : "",
        waitGone: waitGone
      }
    }
    root._schedulePublish()
    return true
  }
  function _forgetPath(path) { return root._deletePath(path) }

  // --- summon / settle -----------------------------------------------------
  function summon() {
    root._summonLanding = true
    root._publishArmed = true
    root._publish()
  }

  function _settlePassChrome() {
    const panel = root.menuSink && root.menuSink.panel
    const list = panel && panel.listView
    if (!list) return
    if (typeof list.unpinHighlight === "function") list.unpinHighlight()
    const idx = list.autoRevealIndex
    if (idx >= 0) {
      const it = panel.rowsModel && panel.rowsModel[idx]
      if (!it || (!root.menuSink.isExpanded(it) && !root.menuSink.infoOpen(it)))
        list.autoRevealIndex = -1
    }
  }

  Timer {
    id: idleRelease
    interval: 1200
    repeat: false
    onTriggered: root.copyIdle()
  }

  Component.onDestruction: {
    idleRelease.stop()
    root._releaseSecrets()
    if (copyProc.running) copyProc.running = false
    copyProc._sink = null
    copyProc._handle = ""
  }
}
