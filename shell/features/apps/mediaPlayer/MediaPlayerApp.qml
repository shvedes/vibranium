pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters duplicated-name
import QtQuick
import Quickshell
import qs.common
import "../../../common/collections/BoundedCache.js" as BoundedCache

// The media player began as a standalone QML application that read a private
// palette, resolved icons itself and took its file off argv - three things the
// shell already does once for everything it draws. This module keeps the
// player and drops those three.
//
// The facade type is MediaPlayerApp rather than MediaPlayer because
// QtMultimedia already exports a MediaPlayer type; VideoPlayback imports that
// module as MM so the two names cannot collide.
//
// A resident facade over a demand-loaded controller, the same shape as
// features/apps/audioSettings. The singleton cannot be unloaded, so the split is
// not "hide the singleton": UnitGate leases the unit, a Loader holds the
// controller, and the facade releases both after the close has settled. A shell
// that never opens a picture pays for none of the viewer's work - no window, no
// decode, no toolbar - which is what the unit's facade activation
// in the catalog is for.
//
// This file holds no IpcHandler and no `Registry.offer`. Both belong to the
// `app` host (features/apps/AppHost.qml), which is the entry point every app is
// reached through and which dispatches with `Registry.call(name, verb, ...)`;
// an app that also declared its own socket would be a second surface for the
// same window. What this singleton registers is its id and its five verbs,
// which is what `Registry.call("mediaPlayer", ...)` needs.
Singleton {
  id: root

  readonly property string tag: "mediaPlayer"
  readonly property string unitId: "mediaPlayer"

  // Adopt the sections this app wrote before it was renamed. The old keys are
  // read once and copied only into an absent section, so a live mediaPlayer
  // section always wins and the legacy object is left untouched.
  function _migrateState() {
    const legacyViewer = ShellState.section("imageViewer")
    if (legacyViewer !== null && typeof legacyViewer === "object"
        && ShellState.section("mediaPlayer") === null)
      ShellState.setSection("mediaPlayer", legacyViewer)
    const legacyVideo = ShellState.section("videoViewer")
    if (legacyVideo !== null && typeof legacyVideo === "object"
        && ShellState.section("mediaPlayerVideo") === null)
      ShellState.setSection("mediaPlayerVideo", legacyVideo)
  }

  // The Qt pixmap cache outlives the window. Keep saved-file revision keys
  // across a close and reopen so a cached preview of the old bytes cannot win.
  property var _thumbnailRevisions: null
  property int _thumbnailRevisionSeq: 0

  function _invalidateThumbnail(path) {
    const url = Paths.toFileUrl(path)
    if (url === "") return
    const revisions = root._thumbnailRevisions ?? BoundedCache.create(64)
    BoundedCache.put(revisions, url, Date.now() + "-" + root._thumbnailRevisionSeq)
    root._thumbnailRevisions = revisions
    root._thumbnailRevisionSeq++
  }

  function _thumbnailUrl(source) {
    if (source === "" || root._thumbnailRevisionSeq === 0) return source
    const url = Paths.normalizeFileUrl(source)
    const revision = BoundedCache.get(root._thumbnailRevisions, url)
    // The local reader ignores the query; the pixmap cache includes it.
    return revision === undefined ? source : url + "?vb-thumbnail=" + revision
  }

  // `visible` is the state, and it is deliberately NOT persisted. The mixer
  // keeps its flag across a shell reload through PersistentProperties; this one
  // does not, because the viewer's content is the file it was opened on and
  // that file is not persisted either. Restoring the flag alone would restore a
  // titled, visible, empty window over no image at all - the window would claim
  // a picture it does not have. A window that opens empty is honest; a window
  // that is visible because a boolean survived a reload is not.
  property bool visible: false

  // This window takes no part in the shell's exclusive-surface protocol, and
  // that is a fact about what it is rather than a shortcut past the mechanism.
  // The protocol keeps one current holder per claim id and closes the previous
  // holder as soon as another id claims, which is right for a WlrLayershell
  // overlay competing for the screen and wrong for a regular toplevel: this
  // window maps as an xdg_toplevel, appears under `hyprctl clients` and is meant
  // to sit beside a file manager while both are open. A real window must stay
  // out of that protocol rather than hold a claim it does not need.

  // --- controller lifecycle ---
  // The lease, the state and the Loader are the shared UnitLease; what each
  // facade keeps is when to give the controller back.
  readonly property string gateOwner: "mediaPlayer-facade"

  UnitLease {
    id: lease
    unitId: root.unitId
    owner: root.gateOwner
    controllerComponent: controllerComp
  }

  readonly property alias controllerState: lease.phase
  readonly property alias controllerError: lease.error
  // The facade is ready as soon as this singleton exists; the boot drain
  // waits for that, not for a controller.
  readonly property bool facadeReady: root.tag !== ""
  readonly property alias constructions: lease.constructions

  // --- public read surface (projected) ---

  // The file the window is showing, or "" for no controller, no window, or a
  // window holding no image. One projection so `status()` and any in-process
  // reader cannot disagree about which file is on screen, and a reader between
  // two opens gets an empty string rather than a reference to a window that no
  // longer exists.
  readonly property string currentPath: root._currentPath()

  Component.onCompleted: {
    root._migrateState()
    Registry.register("mediaPlayer", root)
  }

  Component.onDestruction: {
    closeSettle.stop()
    // The controller goes before the lease does, so no gate observer ever sees
    // the unit released while its child is still alive. The controller's own
    // destruction takes its Loader with it, and the window and the whole image
    // tree under it go with that.
    lease.teardown()
    Registry.unregister("mediaPlayer")
  }

  // --- open / close ---
  //
  // The three verbs, and the facade's whole interactive surface. They are
  // functions and NOT a property pair: a `readonly property bool open` beside
  // `function open()` is one name in QML, the function wins, and every read of
  // the property then returns a function object - which is truthy, so a
  // binding guarded on "is the viewer open" quietly passes while the window is
  // shut. `visible` is the state; `open()` is the verb.
  function show() {
    if (root.visible) return true
    // Demand first: without a controller there is no window to show, so
    // `visible` must not be set either.
    const controller = lease.demand()
    if (controller === null || controller.startupError !== "") return false
    closeSettle.stop()
    root.visible = true
    return controller.startupError === ""
  }
  function hide() {
    if (!root.visible) return
    root.visible = false
    lease.controller?.retireRequest()
    // The window unmaps the tick the facade hides it, while its holder stays
    // loaded through the settle; teardown retires it after the compositor has
    // taken the surface down. A window that opens again inside the settle
    // stops it and reuses the holder.
    closeSettle.restart()
  }
  function windowFailed(controller) {
    if (controller === lease.controller) root.hide()
  }
  // `present` accepts a request for the window. The controller loads the
  // window on demand and focuses it immediately if it is already open.
  function present() {
    if (root.visible) {
      if (lease.controller !== null) lease.controller.focusWindow()
      return true
    }
    return root.show()
  }
  // The public close verb goes through the window's own guard, so an IPC or
  // launcher close asks before discarding unsaved marks just like the
  // compositor's close event. The window's accepted path calls hide(), which
  // is the force verb this function falls back to.
  function close() {
    if (root.visible && lease.controller !== null) {
      const holder = lease.controller.window
      if (holder !== null && holder !== undefined
          && typeof holder.requestClose === "function"
          && holder.requestClose() === false) return false
    }
    root.hide()
    return !root.visible
  }

  // --- paths ---
  //
  // Hand the path to the controller before presenting. It can queue the
  // request until the window is ready.
  //
  // The input is validated before anything is demanded, so a refused path costs
  // no unit lease, no controller and no window: a refusal is not an open that
  // went badly, and leaving a controller built behind one would hand the next
  // caller a tree this one never used.
  // Typed URL resolution for the host. Blank is tested with trim, but the
  // original nonblank string is passed to `_asUrl` so leading/trailing spaces
  // in a filename survive as encoded path characters. No controller is
  // demanded here: validation costs no lease and constructs no window.
  function asUrl(path) {
    const raw = path === undefined || path === null ? "" : String(path)
    if (raw.trim() === "") return ""
    return root._asUrl(raw)
  }

  // The typed result behind `app call mediaPlayer openPath`. A refused path
  // or an unavailable unit is reported as a record by the host; no human
  // string is parsed to decide the reply.
  function openPath(path) {
    const url = root.asUrl(path)
    if (url === "") return { error: "invalid-argument" }
    const controller = lease.demand()
    if (controller === null || controller.startupError !== "") return { error: "unavailable" }
    if (controller.openPath(url) !== true) return { error: "refused" }
    if (root.present() !== true) return { error: "unavailable" }
    return { state: "accepted", url: url }
  }

  // In-process handoff from the screenshots service. It is deliberately not
  // an IPC verb: only the capture flow knows the reserved save path and flow
  // id, and both are answered through the service's noteSaved/noteCancelled
  // callbacks. The public `app call mediaPlayer openPath` surface stays a
  // plain viewer open.
  function annotatePath(path, savePath, flowId) {
    const url = root.asUrl(path)
    if (url === "") return { error: "invalid-argument" }
    const controller = lease.demand()
    if (controller === null || controller.startupError !== "") return { error: "unavailable" }
    if (controller.annotatePath(url, String(savePath ?? ""),
      Number(flowId) || 0) !== true) return { error: "refused" }
    if (root.present() !== true) return { error: "unavailable" }
    return { state: "accepted", url: url }
  }

  function cancelAnnotation(flowId) {
    const id = Number(flowId)
    if (!(id > 0) || lease.controller?.cancelAnnotation(id) !== true) return false
    // The flow is already cancelled; finish the close rather than re-entering
    // the save prompt the cancelled annotation mode may still look dirty to.
    root.hide()
    return !root.visible
  }

  // The URL a named absolute path or `file:` URL becomes, or "" when the input
  // cannot be resolved without guessing a base. An absolute path is encoded
  // per segment via Paths.toFileUrl and a `file:` URL is normalized the same
  // way, because a raw "#", "?", "%" or space in a file name is a
  // fragment/query/escape delimiter in a URL: concatenating "file://" + path
  // truncates "a#b.png" to "a" and the Image never loads.
  //
  // A relative path is refused rather than resolved. The superseded standalone
  // viewer resolved argv with `Qt.resolvedUrl`, which resolves against the QML
  // file's OWN directory - a base that means something only because the viewer
  // was a file on disk beside its own window, and that has no meaning at all
  // for an argument arriving over IPC, where the caller's working directory is
  // not this process's. Guessing a base here would open whatever happened to
  // sit next to the source file, so the answer refuses and names the reason
  // instead.
  function _asUrl(asked) {
    if (asked.startsWith("file:")) return Paths.normalizeFileUrl(asked)
    if (asked.startsWith("/")) return Paths.toFileUrl(asked)
    return ""
  }

  // The window's file, or "" for no controller, no window or no image. Every
  // read goes through here so the null case is stated once: a `Loader` with
  // nothing loaded hands back null, and a holder that carries no `currentPath`
  // hands back undefined, and neither is a string.
  function _currentPath() {
    if (lease.controller === null || lease.controller === undefined) return ""
    const holder = lease.controller.window
    if (holder === null || holder === undefined) return ""
    const path = holder.currentPath
    return path === undefined || path === null ? "" : String(path)
  }

  // Boot's unit teardown hook calls this by name on every facade, so the shared
  // lease teardown is republished under the name the hook owns.
  function teardownController() {
    root.hide()
    closeSettle.stop()
    return lease.teardown()
  }

  // --- verbs ---
  //
  // Fixed arity, because Quickshell's IpcHandler enforces exact arity and the
  // `app` host forwards what it was given. The host owns `list`, `help` and
  // `ping`; what an app answers for itself is how it opens, how it closes, what
  // it is showing and what state its controller is in.
  //
  // `path` is in the payload and the mixer's graph details are not, and the
  // difference is what each app holds: a node id and a stream name describe a
  // graph the shell owns elsewhere and publishes nowhere, while a path is the
  // whole of this app's content and the caller asking named it.
  function status() {
    const unit = UnitGate.state(root.unitId)
    return JSON.stringify({
      visible: root.visible,
      controller: root.controllerState,
      controllerError: root.controllerError,
      constructions: root.constructions,
      path: root.currentPath,
      owners: unit === null ? 0 : unit.ownerCount
    })
  }

  // The controller, and nothing else: a Loader with no source until the first
  // demand, so a facade that is only a registry entry holds no window, no
  // decode and no screen gate.
  Component {
    id: controllerComp

    MediaPlayerController {}
  }

  // The settle outlasts the window's own disappearance by a frame and a half.
  // Bounded and one-shot: an open that arrives first stops it.
  Timer {
    id: closeSettle
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: lease.teardown()
  }

}
