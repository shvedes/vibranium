pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQml
import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.menu
import "Model.js" as Model
import "../../common/text/UnitIpc.js" as UnitIpc
import Vibranium.Common.Core 1.0

// Pass is an ordinary menu service. Its whole user-facing surface is two
// dynamic pages built from the controller's five store facts; it has no
// window, no row renderer, no key handling and no navigation state of its own.
// The menu owns the surface, the stack and the focus; this object owns the
// derivation, the providers keyed by row id, the verbs and the one credential
// exit path.
//
// "One state, many derivations": the controller writes entries, allDirs,
// gitReady, passBinary and initialized. Everything on screen is a function of
// those five values, recomputed on a single deferred publish edge. Publishing
// is the only writer of the page table, the provider table and the page API,
// and it re-supplies all three on every injection because a container load
// drops injected pages.
Singleton {
  id: root

  readonly property string tag: "pass"
  readonly property string unitId: "pass"
  readonly property string menuPage: "pass-menu"
  readonly property string vaultPage: "pass-vault"

  // --- controller lifecycle ------------------------------------------------
  // The resident facade leases a demand-loaded controller. A shell that never
  // summons Pass pays for no probe, no find scan and no store child.
  readonly property string gateOwner: "pass-facade"

  UnitLease {
    id: lease
    unitId: root.unitId
    owner: root.gateOwner
    controllerComponent: controllerComp
  }

  readonly property alias controllerState: lease.phase
  readonly property alias controllerError: lease.error
  readonly property alias constructions: lease.constructions
  readonly property bool facadeReady: root.tag !== ""

  // --- public read surface (projection, empty/unknown while controller gone)
  readonly property string storeDir: lease.controller !== null ? lease.controller.storeDir : ""
  readonly property bool initialized: lease.controller !== null ? lease.controller.initialized : false
  readonly property var entries: lease.controller !== null ? lease.controller.entries : []
  readonly property var allDirs: lease.controller !== null ? lease.controller.allDirs : []
  readonly property bool busy: lease.controller !== null ? lease.controller.busy : false
  readonly property string passBinary: lease.controller !== null ? lease.controller.passBinary : "unknown"
  readonly property bool gitReady: lease.controller !== null ? lease.controller.gitReady : false
  readonly property var keyChoices: lease.controller !== null ? lease.controller.keyChoices : []
  readonly property string lastError: Model.statusError(
    lease.controller === null ? "" : lease.controller.lastError, root._copyError)

  // --- standalone projection seam -----------------------------------------
  // The pure derivation, page publication, provider table and credential
  // transport live in PassProjection, which imports no feature panel or
  // compositor window type. Production wires the real Menu/SecretStore/Exec
  // sinks; the singleton keeps its lifecycle, IPC and command verbs.
  readonly property var pageFacts: proj.pageFacts
  property bool _publishArmed: proj._publishArmed
  property bool _forcePublish: proj._forcePublish
  property string _lastPublishSig: proj._lastPublishSig
  property var _secretHandles: proj._secretHandles
  property string _copyError: proj._copyError
  property var _landing: proj._landing
  property bool _summonLanding: proj._summonLanding
  onPageFactsChanged: root._schedulePublish()

  PassProjection {
    id: proj

    entries: root.entries
    allDirs: root.allDirs
    gitReady: root.gitReady
    passBinary: root.passBinary
    initialized: root.initialized

    menuSink: ({
      buildDynamicPage: (id, title, width, items, opts) => Menu.buildDynamicPage(id, title, width, items, opts),
      injectPage: (page, api, index) => Menu.injectPage(page, api, index),
      jumpTo: (id, row) => Menu.jumpTo(id, row),
      resetFlow: item => Menu.resetFlow(item),
      itemByUid: uid => Menu.itemByUid(uid),
      setExpanded: (it, v) => Menu.setExpanded(it, v),
      setExpandedBatch: (list, v) => Menu.setExpandedBatch(list, v),
      slotCloseFinished: it => Menu.slotCloseFinished(it),
      isExpanded: it => Menu.isExpanded(it),
      infoOpen: it => Menu.infoOpen(it),
      visibleIndexOfUid: (page, uid) => Menu.visibleIndexOfUid(page, uid),
      get panel() { return Menu.panel },
      get frame() { return Menu.frame }
    })
    secretSink: ({
      feed: (handle, sink) => SecretStore.feed(handle, sink),
      drop: handle => SecretStore.drop(handle),
      notify: (summary, body) => Exec.notifyStatus(summary, body)
    })
    storeSink: ({
      moveEntry: (a, b) => root.moveEntry(a, b),
      createFolder: p => root.createFolder(p),
      insertEntry: (p, s, f) => root.insertEntry(p, s, f),
      generateEntry: (p, f) => root.generateEntry(p, f),
      requestDelete: p => root.requestDelete(p)
    })
  }
  function _publishSig() { return proj._publishSig() }
  function copySecret(handle) { return proj.copySecret(handle) }
  function copyIdle() { return proj.copyIdle() }
  function _untrackSecret(handle) { proj._untrackSecret(handle); root._secretHandles = proj._secretHandles }
  function _forgetSecret(handle) { proj._forgetSecret(handle); root._secretHandles = proj._secretHandles }
  function _releaseSecrets() { proj._releaseSecrets(); root._secretHandles = proj._secretHandles }
  function _notify(summary, body) { proj._notify(summary, body) }

  // Staged-delete marks belong to the controller work, but the shared map is
  // created here so a row's pending binding survives a controller teardown.
  property OptimisticSet optimistic: OptimisticSet {}
  signal keysReady()
  signal deleteCommitted(string path)

  // Opaque log tokens are minted here, on the resident facade: a token has to
  // keep meaning the same entry across a controller rebuild. The controller
  // passes names in and gets a counter back; no caller holds the pairing.
  readonly property var _tokens: Model.newTokenMap()
  function entryToken(path) { return Model.token(root._tokens, "entry", path) }
  function folderToken(dir) { return Model.token(root._tokens, "folder", dir) }

  // --- page publication (delegated to PassProjection) ---------------------
  function _schedulePublish() { proj._schedulePublish() }
  function _publish() {
    // Mirror writable projection latches onto the singleton so existing
    // boot/IPC callers can arm a forced publish on the same projection.
    proj._publishArmed = root._publishArmed
    proj._forcePublish = root._forcePublish
    proj._summonLanding = root._summonLanding
    proj._publish()
    root._publishArmed = proj._publishArmed
    root._forcePublish = proj._forcePublish
    root._summonLanding = proj._summonLanding
    root._lastPublishSig = proj._lastPublishSig
    root._landing = proj._landing
  }
  function _surfaceForId(id) { return proj._surfaceForId(id) }
  function _uidFor(id) { return proj._uidFor(id) }
  function _createGroupUid(dir) { return proj._createGroupUid(dir) }
  function _chainFor(path, isDir) { return proj._chainFor(path, isDir) }
  function _landOn(path, isDir, closeGroup, flowUid) {
    proj._landOn(path, isDir, closeGroup, flowUid)
    root._landing = proj._landing
  }
  function _warning(id, text) { return proj._warning(id, text) }
  function _menuRows() { return proj._menuRows() }
  function _createRows(dir) { return proj._createRows(dir) }
  function _fileRows(path) { return proj._fileRows(path) }
  function _moveOptions() { return proj._moveOptions() }
  function _folderRow(dir) { return proj._folderRow(dir) }
  function _vaultRows() { return proj._vaultRows() }
  function _fileGroupRow(file) { return proj._fileGroupRow(file) }
  function _finishFlow(item, ok) { return proj._finishFlow(item, ok) }
  function _runFlow(item, values) { return proj._runFlow(item, values) }
  function _deletePath(path) {
    const ok = proj._deletePath(path)
    root._landing = proj._landing
    return ok
  }
  function _forgetPath(path) { return root._deletePath(path) }
  function _releaseFocusLanding(landing) { return proj._releaseFocusLanding(landing) }
  function _settlePassChrome() { return proj._settlePassChrome() }

  // --- command verbs: one controller, defined refusal when there is none ---
  function _unavailableVerb() { return Model.unavailableVerb(root.controllerState, root.controllerError) }
  function _ctrl() { return lease.demand() }

  function copyEntry(path) {
    const c = root._ctrl()
    return c !== null && c.copyEntry(path) === true
  }
  // Registry verbs named by the menu's declarative `call` specs. They are the
  // same functions the IPC handler uses, so a row and `qs ipc call` cannot
  // disagree about what a copy or an edit does.
  function copy(path) { return root.copyEntry(path) }
  function edit(path) { return root.editEntry(path) }
  function createFolder(path) {
    const c = root._ctrl()
    return c !== null && c.createFolder(path) === true
  }
  function moveEntry(from, to) {
    const c = root._ctrl()
    return c !== null && c.moveEntry(from, to) === true
  }
  function requestDelete(path) {
    const c = root._ctrl()
    return c !== null && c.requestDelete(path) === true
  }
  function removeEntry(path) { return root.requestDelete(path) }
  function insertEntry(path, secret, force) {
    const c = root._ctrl()
    return c !== null && c.insertEntry(path, secret, force) === true
  }
  function generateEntry(path, force) {
    const c = root._ctrl()
    return c !== null && c.generateEntry(path, force) === true
  }
  function editEntry(path) {
    const c = root._ctrl()
    return c !== null && c.editEntry(path) === true
  }
  function initStore(key) {
    const c = root._ctrl()
    return c !== null && c.initStore(key) === true
  }
  function requestKeys() {
    const c = root._ctrl()
    return c !== null && c.requestKeys() === true
  }
  function push() {
    const c = root._ctrl()
    return c !== null && c.push() === true
  }
  function pull() {
    const c = root._ctrl()
    return c !== null && c.pull() === true
  }
  function teardownController() { return lease.teardown() }

  // --- summon / dismiss ----------------------------------------------------
  // The menu is the surface. Summoning arms the root-frame landing, re-probes
  // the binary (a package installed while Pass was closed must be picked up)
  // and refreshes the facts; the deferred publish then lands pass-menu.
  function open() {
    // The CTRL-ALT-P keybind calls `pass open`. On the Pass page that is a
    // toggle: a second press must dismiss the same surface, not re-summon it.
    // A menu showing some other page is still a summon, not a close.
    if (root.ownsFrame()) return root.close()
    const c = lease.demand()
    if (c === null) return root._unavailableVerb()
    root._summoned = true
    c.probeBinary()
    c.refresh()
    // The settings catalog is only the host bundle: jumpTo/hasPage need a
    // bundle before an injected page can be landed. Open it first, then
    // publish in the same turn so frame one is already pass-menu.
    if (typeof Menu !== "undefined" && Menu && !Menu.open) {
      if (!Menu.openFile(Paths.settingsCatalogPath + "#main"))
        return root._unavailableVerb()
    }
    // Set after openFile: a cold controller's fact binding can arm a publish
    // that runs inside _buildFromFile's synchronous job wait, while the host
    // bundle is still null. That publish must not spend the summon landing.
    root._summonLanding = true
    root._publishArmed = true
    root._publish()
    // A summon starts in list mode with the row cursor live. The field is a
    // search entry point, not the initial focus: the first printable key goes
    // through the panel's type-to-search route into the global query.
    Qt.callLater(() => {
      if (Menu.panel && typeof Menu.panel.focusFilter === "function")
        Menu.panel.focusFilter("list")
    })
    return "ok"
  }
  function ownsFrame() {
    return typeof Menu !== "undefined" && Menu && Menu.open && Menu.frame
      && (Menu.frame.id === root.menuPage || Menu.frame.id === root.vaultPage)
  }
  function close() {
    if (root.ownsFrame()) {
      if (Menu.panel && typeof Menu.panel.focusFilter === "function")
        Menu.panel.focusFilter("list")
      Menu.close()
    }
    return "ok"
  }
  function toggle() { return root.ownsFrame() ? root.close() : root.open() }

  // Only a copy-only demand (no summon yet) gives its controller back after
  // the grace: a summoned controller stays warm for the next open.
  property bool _summoned: false
  function _releaseIfIdle() {
    if (root.controllerState !== "ready" || lease.controller === null) return false
    if (root._summoned) return false
    if (!proj.copyIdle() || root._secretHandles.length > 0 || lease.controller.copyPending === true) {
      idleRelease.restart()
      return false
    }
    return root.teardownController()
  }

  Timer {
    id: idleRelease
    interval: 1200
    repeat: false
    onTriggered: root._releaseIfIdle()
  }

  // --- boot / registry / ipc -----------------------------------------------
  Component.onCompleted: {
    IpcRouter.register("pass", root, {
      "pass.open": function () { return ipc.open() },
      "pass.close": function () { return ipc.close() },
      "pass.toggle": function () { return ipc.toggle() },
      "pass.copy": function (a) { return ipc.copy(a.path) },
      "pass.status": function () { return ipc.status() },
      "pass.ping": function () { return ipc.ping() }
    })
    Registry.offer("pass", {
      title: "Password manager",
      description: "Manage password-store entries",
      verbNames: ["open", "copy", "close", "toggle", "status", "help", "ping"]
    })
    Registry.register("pass", root)
    // A cheap warm probe at boot: the first summon then shows a warm vault.
    Idle.run(() => {
      if (lease.controller !== null) return
      if (root._summoned) return
      if (lease.demand() !== null) idleRelease.stop()
    }, 0, 0, "pass-prewarm")
  }

  // A container load drops every injected page and its API. Republishing is
  // the same derivation as a fact change - no retry loop, no fresh state.
  Connections {
    target: PageHost
    function onPagesDropped() {
      root._forcePublish = true
      root._schedulePublish()
    }
  }

  Component.onDestruction: {
    IpcRouter.unregister("pass", root)
    idleRelease.stop()
    root.teardownController()
    root._releaseSecrets()
    Registry.unregister("pass")
  }

  IpcHandler {
    id: ipc
    target: "pass"
    function help(command: string): string {
      return UnitIpc.help("pass", "Password manager", "Manage password-store entries", [
        { name: "open", help: "open the Password manager menu page" },
        { name: "copy", help: "(path) copy line 1 to the clipboard" },
        { name: "close", help: "close the Pass page" },
        { name: "toggle", help: "toggle the Pass page" }
      ], command)
    }
    function ping(): string { return "pong" }
    function open(): string { return root.open() }
    function close(): string { return root.close() }
    function toggle(): string { return root.toggle() }
    function status(): string {
      const unit = UnitGate.state(root.unitId)
      return JSON.stringify({
        storeDir: root.storeDir,
        initialized: root.initialized,
        count: root.entries.length,
        dirs: root.allDirs.length,
        busy: root.busy,
        lastError: root.lastError,
        page: root.ownsFrame() ? Menu.frame.id : "",
        git: root.gitReady,
        pass: root.passBinary,
        controller: root.controllerState,
        controllerError: root.controllerError,
        constructions: root.constructions,
        owners: unit === null ? 0 : unit.ownerCount
      })
    }
    function copy(path: string): string {
      const c = lease.demand()
      if (c === null) return root._unavailableVerb()
      return c.copyEntry(path || "") ? "ok" : "error:copy"
    }
  }

  Component {
    id: controllerComp

    PassController {
      optimistic: root.optimistic
      onKeysReady: root.keysReady()
      onDeleteCommitted: path => {
        // A committed delete always republishes, even when the cached fact
        // signature happens to look unchanged. No deleted row survives a
        // commit on a stale page.
        root._forcePublish = true
        root._schedulePublish()
        root.deleteCommitted(path)
      }
    }
  }
}
