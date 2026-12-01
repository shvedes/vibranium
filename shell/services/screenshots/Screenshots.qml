pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import qs.common
import qs.services as Services
import "../../common/capture/ShotLib.js" as ShotLib
import "../../common/process/ProcControl.js" as ProcControl
import "../../common/capture/RectMath.js" as RectMath
import "../../common/text/UnitIpc.js" as UnitIpc
import "../../common/text/StringUtils.js" as SU
import "../../common/collections/EntryMap.js" as EntryMap

// Headless capture protocol, IPC and state owner. A mode resolves its
// target, grabs one physical frame, probes its decoded size, saves it
// directly, and optionally runs an exact area crop, clipboard offer,
// notification, and annotation flow.
//
// What actually captures a frame: the grab is a Quickshell screen capture
// against the Hyprland compositor, so neither `grim` nor `wl-copy` is in
// the capture path, and the encoder is the file's suffix rather than a
// process. `magick` appears once, in the exact-area crop, and `wl-copy`
// once, in the clipboard offer; neither is on the path that produces the
// frame.
//
// The annotation surfaces are not ours: the region selector, the capture
// picker, the native window selector and the editor are demanded on demand
// through the neutral
// AnnotationActions contract and owned by an on-demand controller, so
// this file holds no annotation type and constructs no view. What crosses
// the boundary is a request record and a request id, which is also the
// identity every flow check below validates against.
//
// SPLIT MAP (one owner each, no behavior change): Flow (capture flow:
// mode resolve, target screen, frame grab, attempts, _flow/_activeFlow
// guards), Delivery (persist + offer: save, clipboard copy, daemon
// toast, emit, crop), AnnotateBridge (annotation handoff: request
// records + ids over the AnnotationActions contract, editor/picker
// demand).
Singleton {
  id: root

  readonly property string tag: "screenshots"

  // Schema options, rev-captured so settings edits apply live.
  readonly property string fileType: {
    Settings.rev
    const v = Settings.value("shell.screenshots.fileType")
    return v === "jpeg" ? "jpeg" : "png"
  }
  // Auto-annotate owns the only write: its Save must produce a file, so the
  // stored choice is ignored while it is on (the settings row is disabled).
  // The stored save preference, independent of the annotator's forced save.
  readonly property bool _saveSetting: {
    const v = Settings.value("shell.screenshots.saveToDisk")
    return Settings.rev >= 0 && v !== false
  }
  readonly property bool saveToDisk: root.autoAnnotate || root._saveSetting
  readonly property bool showNotification: Settings.value("shell.screenshots.showNotification") !== false
  // How long a completion toast lives. One number, because the action toast
  // and the plain toast must agree about it: the action toast hands it to the
  // daemon (`x-vb-timeout`) with `-t 0` so the waiting client has no clock of
  // its own, while the plain toast, which has no waiter, still passes it as
  // `-t`. Two readers, one owner.
  readonly property int toastTimeoutMs: 3000
  readonly property bool autoAnnotate: Settings.value("shell.screenshots.autoAnnotate") === true
  readonly property bool captureCursor: Settings.value("shell.screenshots.captureCursor") === true
  readonly property var _lockState: Bus.latest("lockscreen.state")
  readonly property bool sessionLocked: root._lockState !== null
    && root._lockState.locked === true
  readonly property string runtimeDir:
    Paths.vibraniumRuntime + "/screenshots-" + Quickshell.processId
  property bool _runtimeReady: false
  property bool _runtimeFailed: false
  property var _queuedStart: null
  property var _activeDelivery: null
  property var _ownedPaths: []
  property string _flow: ""
  property int _flowSeq: 0
  property int _activeFlow: 0
  // Token for the exclusive-surface claim the running flow holds, released
  // by _releaseFlow() and by Component.onDestruction.
  property var _claimToken: null
  // True while the running flow asked to keep the screen as it stands, in
  // which case it holds no claim and nothing it does dismisses an open
  // overlay. Flow state rather than an argument because the stages that
  // continue an already-claimed flow inherit it from the claim instead.
  property bool _flowKeep: false
  // True from the window selector's request until the flow that grabbed its
  // frame is released. The privacy dots key off this so they cannot land in
  // a window shot; every other capture mode leaves them alone.
  property bool windowCaptureActive: false
  // Annotation request ids (0 = no view). They are the only handle this
  // service keeps on the annotation surfaces: the request record behind an
  // id carries the screen and the job/flow identity each check needs, and
  // releasing the id is what tears the view down.
  property int _editorRequest: 0
  property int _pickerRequest: 0
  property int _windowRequest: 0
  property int _regionRequest: 0
  property var _focusProbe: null
  // The activewindow probe must never hang a capture: if hyprctl never
  // exits, the watchdog kills it and drops the probe so the flow can fail
  // or fall through instead of stalling.
  readonly property int focusProbeTimeoutMs: 5000
  property var _cropProcess: null
  property var _cropJob: null
  property var _mkdirProcess: null
  property var _startupProcess: null
  property var _sourceStatProcess: null
  // The waiting notify-send children behind the completion toasts, one per
  // toast. An array rather than one slot because a second capture gets its own
  // notification instead of replacing the first, so the earlier waiter is
  // still live and still owes its own shot's action. Also keeps QML GC from
  // taking a live waiter.
  property var _toastProcesses: []
  property var _copyProcesses: []
  property int _jobSeq: 0
  property int _activeJob: 0
  property int _editorUid: -1

  onSessionLockedChanged: {
    if (sessionLocked) root._cancelActiveFlow("session-locked")
  }

  // Per-stage wall clock. A capture is a sequence of asynchronous hops and
  // each stage stamps itself on the way in. The marks are replaced wholesale
  // rather than mutated so a capture that is cancelled mid-flight leaves
  // nothing for the next one to read.
  property var _marks: ({})
  property double _t0: 0

  function _mark(name) {
    root._marks = EntryMap.withEntry(root._marks, name, Date.now())
  }

  function _armClock() {
    root._t0 = Date.now()
    root._marks = ({})
  }

  // Raised when a capture completes (file path, "" when clipboard-only or
  // when the annotator path saved over it). The annotation editor (spec
  // 11) and any future bar module bind this.
  signal captured(string path)

  // Last completed shot's path ("" before the first one).
  property string lastPath: ""

  // Screen mode: the focused monitor, falling back to the primary. The choice is
  // made here rather than at the call sites, and the fallback is not a failure:
  // a compositor that has not published a focused monitor yet lands on the
  // primary and the capture is still correct.
  function _targetScreen() {
    const focused = Hyprland.focusedMonitor
    if (focused !== null && focused !== undefined) {
      const s = ShotLib.pickFocusedScreen(Ui.validScreens, screen => {
        const m = Hyprland.monitorFor(screen)
        return m !== null && m !== undefined ? m : null
      }, focused.id)
      if (s !== null) return s
    }
    return Ui.primaryScreen
  }

  function _matchingScreen(screen) {
    return ShotLib.matchScreen(screen, Ui.validScreens)
  }

  // A compositor monitor id mapped back to the output object the rest of the
  // shell binds. Used by the focused-window IPC path, which starts from a
  // toplevel's monitor id rather than a screen.
  function _screenForMonitor(id) {
    const wanted = Number(id)
    if (!isFinite(wanted)) return null
    const screens = Ui.validScreens
    for (let i = 0; i < screens.length; i++) {
      const m = Hyprland.monitorFor(screens[i])
      if (m !== null && m !== undefined && Number(m.id) === wanted) return screens[i]
    }
    return null
  }

  function _screenValid(screen) {
    return root._matchingScreen(screen) !== null
  }

  // The output set moved. This runs on every hotplug, on every resolution
  // change and on every wake, so each branch says what it did about it - a
  // retarget, a cancel, or nothing because the screen survived as the same
  // object. A resolution change makes `matchScreen` return a different object
  // for the same panel, so "retargeted" here does not mean the monitor moved.
  function _screenSetChanged() {
    if (root._pickerRequest !== 0) {
      const request = AnnotationActions.spec(root._pickerRequest)
      const current = request !== null ? root._matchingScreen(request.screen) : null
      // The picker owns a clean frame of its original output. Replacing
      // the output would require capturing through the mapped picker.
      if (current === null || current !== request.screen) {
        root._pickerOutcome(root._pickerRequest, { code: "cancelled" })
        return
      }
    }
    if (root._windowRequest !== 0) {
      const request = AnnotationActions.spec(root._windowRequest)
      const current = request !== null ? root._matchingScreen(request.screen) : null
      if (current === null) {
        root._windowOutcome(root._windowRequest, { code: "cancelled" })
        return
      }
      if (current !== request.screen) {
        AnnotationActions.retarget(root._windowRequest, current)
      }
    }
    if (root._pendingPick !== null) {
      const current = root._matchingScreen(root._pendingPick.screen)
      if (current === null) {
        const flowId = root._pendingPick.flowId
        root._pendingPick = null
        root._releaseFlow(flowId)
        return
      }
      root._pendingPick.screen = current
    }
    if (root._regionRequest !== 0) {
      const request = Services.Tools.regionSpec(root._regionRequest)
      const current = request !== null ? root._matchingScreen(request.screen) : null
      if (current === null) {
        root._regionOutcome(root._regionRequest, { code: "failed", reason: "screen disconnected" })
        return
      }
      if (current !== request.screen) {
        Services.Tools.retargetRegion(root._regionRequest, current)
      }
    }
    if (root._liveRegion !== null) {
      const current = root._matchingScreen(root._liveRegion.screen)
      if (current === null) {
        root._cancelActiveFlow("screen-disconnected")
        root._daemonNotify("Screenshot", "Screen disconnected")
        return
      }
      root._liveRegion.screen = current
    }
    if (root._regionSeed !== null) {
      const current = root._matchingScreen(root._regionSeed.screen)
      if (current === null) {
        root._cancelActiveFlow("screen-disconnected")
        root._daemonNotify("Screenshot", "Screen disconnected")
        return
      }
      root._regionSeed.screen = current
    }
    if (root._editorRequest !== 0) {
      const request = AnnotationActions.spec(root._editorRequest)
      const current = request !== null ? root._matchingScreen(request.screen) : null
      if (current === null) {
        root._cancelActiveFlow("screen-disconnected")
        return
      }
      if (current !== request.screen) {
        AnnotationActions.retarget(root._editorRequest, current)
      }
    }
    if (root._shotScreen !== null) {
      const current = root._matchingScreen(root._shotScreen)
      if (current === null) {
        const jobId = root._activeJob
        root._fail(shotWin, "screen disconnected", root._activeFlow, jobId)
      } else if (current !== root._shotScreen) {
        root._shotScreen = current
        shotWin.targetScreen = current
      }
    }
  }

  // Persistent shot window: one layer surface, one screencopy context and
  // one decode probe reused across captures. Idle releases the surface and
  // capture target so no compositor buffers remain between shots.
  property ShellScreen _shotScreen: null

  LayerSurface {
    id: shotWin

    property ShellScreen targetScreen: null
    property bool directWindow: false
    property QtObject windowSource: null
    property string mode: ""
    property int jobId: 0
    property var config: null

    property alias view: view
    property alias frameProbe: frameProbe

    // Compositor scale for mapping logical selection coordinates to
    // physical frame pixels. The lookup is guarded because a screen the
    // compositor cannot map must fall back rather than throw; the
    // precedence between the two sources is the shared one.
    readonly property real dpr: {
      let scale = 0
      try {
        const scr = screen !== null && screen !== undefined ? screen : root._shotScreen
        const m = scr !== null && scr !== undefined ? Hyprland.monitorFor(scr) : null
        scale = m !== null && m !== undefined ? m.scale : 0
      } catch (e) { scale = 0 }
      return ShotLib.compositorScale(scale, Screen.devicePixelRatio)
    }

    visible: root._shotScreen !== null
    // Full-screen at WlrLayer.Top for the whole frame -> grab -> decode ->
    // save hop, and nothing in it wants input: the ScreencopyView is
    // opacity: 0 and the decode probe is visible: false. Without an empty
    // region the surface is still the topmost pointer target in the
    // compositor for that interval and a click during it is swallowed.
    mask: Region { width: 0; height: 0 }
    surface: "vibranium:capture"
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
    screen: root._shotScreen

    ScreencopyView {
      id: view

      property int attempts: 0

      // The ratio Qt renders an ItemGrabResult target at: this window's own
      // effective DPR. Screen.devicePixelRatio is a different number whenever
      // Qt's ratio is already folded into the window's logical size (a
      // 1600x900 surface over a 1920x1080 frame reports 2 there and 1.2
      // here), and a target divided by the wrong one saves a fraction of the
      // frame - which then leaves every selection mapped onto a grid smaller
      // than the file it is cut from. Read off the window that owns it, whose
      // devicePixelRatio is notifying: a capture that follows this window onto
      // an output of another scale re-derives the target instead of keeping
      // the ratio it mapped with.
      readonly property real reportedDpr: shotWin.devicePixelRatio > 0
        ? shotWin.devicePixelRatio
        : ShotLib.qtDpr(Screen.devicePixelRatio)

      width: shotWin.directWindow ? sourceSize.width / reportedDpr : shotWin.width
      height: shotWin.directWindow ? sourceSize.height / reportedDpr : shotWin.height
      captureSource: shotWin.directWindow ? shotWin.windowSource : shotWin.targetScreen
      live: false
      paintCursor: root.captureCursor
      opacity: 0

      // The frame is the compositor's, not a child's. This is where it
      // lands, and `attempts` is the poll count the frameTimer gave up
      // on if it ever has to - so the number that explains a slow capture
      // is the number that explains a failed one.
      //
      // The signal is the delivery channel: a frame that lands settles
      // on this tick through _settleFrame below - no interval collapse,
      // no 1ms restart hack. The poll alongside only re-requests frames
      // (bounded retries); the grabWatchdog bounds the whole wait.
      onHasContentChanged: {
        if (hasContent !== true) return
        const win = frameTimer.win
        if (win === null || win.view !== view) return
        frameTimer.stop()
        root._settleFrame(win)
      }

      // The compositor ended the stream, which is a reason no frame is
      // coming rather than a reason to wait out the next 250ms interval.
      // `shotWin.visible` is the liveness gate: it is bound to
      // root._shotScreen !== null, so it is true only while a capture is
      // armed and _releaseShot clears it - which is what bounds this. The
      // ladder still decides when to give up, because this re-request does
      // not spend an attempt: frameTimer keeps polling alongside it and
      // fails the job at the eighth, so a stream that ends without content
      // ends the capture rather than re-arming forever.
      onStopped: {
        if (shotWin.visible && !view.hasContent) view.captureFrame()
      }
    }

    // Hidden probe: decodes the grabbed frame URL and reports its saved
    // pixel size. cache:false is scoped to this full-res probe only: a
    // cached grab would pin a full-frame texture per capture, and the
    // probe fires once per capture (capture flow, never per frame), so
    // no debounce window applies.
    Image {
      id: frameProbe

      visible: false
      cache: false
      source: ""

      onStatusChanged: {
        if (status !== Image.Ready || root._pendingFinish === null) return
        const pending = root._pendingFinish
        const jobId = Number(pending.jobId) || 0
        const flowId = Number(pending.flowId) || 0
        if (jobId <= 0 || flowId <= 0 || pending.win !== shotWin
          || jobId !== root._activeJob || flowId !== root._activeFlow
          || String(frameProbe.source) !== String(pending.url)) return
        decodeTimer.stop()
        root._finish(shotWin, frameProbe, jobId, flowId)
      }
    }

  }

  // Release the shot window back to idle. The view and probe persist for
  // the next capture.
  function _releaseShot() {
    frameTimer.win = null
    grabWatchdog.stop()
    shotWin.frameProbe.source = ""
    root._shotScreen = null
    shotWin.targetScreen = null
    shotWin.windowSource = null
    shotWin.directWindow = false
    shotWin.jobId = 0
    shotWin.config = null
    root._activeShot = null
  }

  // Shared capture tail: teardown, then an optional region cut,
  // then either immediate delivery (clipboard copy, daemon toast,
  // emit) or the deferred annotation flow.
  function _finishTail(job) {
    const jobId = Number(job.jobId) || 0
    const flowId = Number(job.flowId) || 0
    if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) {
      root._removeJobPaths(job.path, job.cropTo)
      return
    }
    if (job.win !== null && job.win !== undefined) job.win.frameProbe.source = ""
    root._grabResult = null
    if (job.cropTo !== "" && job.cropTo !== undefined && job.crop !== null && job.crop !== undefined) {
      root._startCrop(job, String(job.path), String(job.cropTo), flowId, jobId)
      return
    }
    root._deliverTail(job)
  }

  // An external cropper, and deliberately so. The shell-native equivalent is
  // a QImage-backed Canvas - AnnotationEditor's exportCanvas does exactly this
  // on save, measured at 18ms against magick's 88ms here - but a Canvas only
  // reaches onPaint inside a MAPPED window, and a region capture's window
  // belongs to the annotation overlay, which the headless service cannot
  // reach. Hosting the canvas in this file's own shotWin does not help either:
  // that window is only mapped for a fullscreen capture, which is the one mode
  // that never crops. So the cut stays a process until either the overlay
  // performs it (a contract change - the service hands it the rect and the
  // destination and awaits the file) or the service maps a window of its own.
  function _startCrop(job, full, dst, flowId, jobId) {
    const c = job.crop
    const argv = Exec.setsidTimeoutCmd(["magick", full, "-crop",
      c.w + "x" + c.h + "+" + c.x + "+" + c.y, "+repage", dst], 15)
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      root._removeJobPaths(full, dst)
      root._fail(job.win, "crop process failed", flowId, jobId)
      return
    }
    root._cropProcess = proc
    root._cropJob = job
    proc.exited.connect((code) => {
      const timedOut = code === 124
      proc.destroy()
      if (root._cropProcess === proc) root._cropProcess = null
      if (root._cropJob === job) root._cropJob = null
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) {
        root._removeJobPaths(full, dst)
        return
      }
      if (code !== 0) {
        root._removeJobPaths(full, dst)
        root._fail(job.win, timedOut ? "crop timed out" : "crop failed", flowId, jobId)
        return
      }
      Exec.rm(full)
      root._forgetPath(full)
      job.path = dst
      job.cropTo = ""
      root._deliverTail(job)
    })
    proc.running = true
  }

  function _deliverTail(job) {
    if (job.mode === "region-seed") {
      root._activeJob = 0
      root._releaseShot()
      root._openRegionSeed(job)
      return
    }
    root._activeJob = 0
    root._releaseShot()
    if (job.defer) {
      root._deferAnnotate(job)
      return
    }
    root._pendingAnnotate = null
    const delivery = {
      mode: job.mode, path: job.path, prev: root.lastPath,
      config: job.config, flowId: job.flowId,
      w: job.crop !== null && job.crop !== undefined
        ? (job.crop.w || 0) : (job.frameW || 0),
      h: job.crop !== null && job.crop !== undefined
        ? (job.crop.h || 0) : (job.frameH || 0)
    }
    root._activeDelivery = delivery
    // A toast with actions still needs the image after the clipboard copy, so
    // the runtime temp outlives this call until the notification answers.
    const keepForToast = job.config.showNotification === true
    root._copyImage(job.path, !job.config.saveToDisk && !keepForToast, delivery,
      () => root._finishDelivery(delivery),
      () => root._failDelivery(delivery, "Clipboard image copy failed"))
  }

  // The annotate step of a deferred capture: the temp stays owned by the
  // pending record until the editor answers.
  function _deferAnnotate(job) {
    root._pendingAnnotate = {
      temp: job.path, final: job.finalPath, prev: root.lastPath,
      config: job.config, flowId: job.flowId, screen: job.screen
    }
    if (!root.annotate(job.path, job.flowId)) {
      root._abortPendingAnnotate("Annotator unavailable")
    }
    gc()
  }

  // Deferred-annotation handshake (unique temp file, see _finishTail).
  // Set only by a deferred tail; a direct annotate/save leaves it null so
  // stray callbacks can never resurrect ancient paths.
  property var _pendingAnnotate: null

  // True while an annotator window is open. New capture flows are
  // refused while set: overlapping a fresh capture onto an open editor
  // clobbers _pendingAnnotate (leaking temps, confusing lastPath and
  // the clipboard), stacks Exclusive overlays that fight for focus
  // and configure, and interleaves logs beyond readability. Cleared
  // by every editor exit, which all funnel through noteSaved /
  // noteCancelled below.
  property bool _editorOpen: false

  // One flow at a time, and the refusal is the interesting half: a second
  // capture keypress during a live flow is dropped here, which looks to a
  // user exactly like a screenshot key that did nothing.
  //
  // `keepSurfaces` takes no claim at all, and the claim IS the dismissal:
  // taking it fires the closer of whichever overlay holds the screen, so a
  // flow that claims can never photograph an open menu - the one thing a
  // capture pressed over a menu is for. Skipping it is safe for the copy
  // because the shot window contributes nothing to what the compositor
  // hands back: transparent color, an empty input mask, no keyboard focus,
  // and a screencopy child at opacity 0.
  function _claimFlow(kind, keepSurfaces) {
    if (root.sessionLocked) {
      root._daemonNotify("Screenshot", "Screenshots are unavailable while locked")
      return 0
    }
    if (root._flow !== "") return 0
    root._flowSeq++
    root._activeFlow = root._flowSeq
    root._flow = kind
    root._flowKeep = keepSurfaces === true
    if (!root._flowKeep) {
      // `keepOnWorkspace`: an annotation in progress is a document, not a
      // menu, so a workspace switch must not throw the capture away. Every
      // other claimant is dismissed by the switch.
      root._claimToken = SurfaceClaim.claim("screenshots", root._cancelActiveFlow, root,
        { keepOnWorkspace: true })
    }
    root._armClock()
    return root._activeFlow
  }

  function _releaseFlow(id) {
    // The flow-id guard runs first: ~20 sites call this, and a late one
    // from a finished flow must not release the claim a newer flow holds.
    if (!ShotLib.flowLive(id, root._activeFlow)) return
    root.windowCaptureActive = false
    // A picker handoff that never settled dies with its flow.
    pickerUnmapTimer.stop()
    root._pickerUnmapFlow = 0
    root._pickerUnmapNamespace = ""
    root._activeFlow = 0
    root._flow = ""
    root._flowKeep = false
    SurfaceClaim.release(root._claimToken)
    root._claimToken = null
    root._t0 = 0
    root._marks = ({})
  }

  // The set of files this flow owns and will delete. Reported at release so
  // a leftover temp is visible as "owned=1" on a flow that ended, which is
  // the shape a leak takes; the names are leaves only, and only on the
  // teardown line where the count is the point.
  function _ownPath(path) {
    const value = String(path ?? "")
    if (value === "" || root._ownedPaths.includes(value)) return
    root._ownedPaths = root._ownedPaths.concat([value])
  }

  function _forgetPath(path) {
    root._ownedPaths = root._ownedPaths.filter(p => p !== String(path ?? ""))
  }

  function _removeJobPaths(path, cropTo) {
    const paths = [String(path ?? "")]
    const crop = String(cropTo ?? "")
    if (crop !== "" && !paths.includes(crop)) paths.push(crop)
    for (let i = 0; i < paths.length; i++) {
      if (paths[i] === "") continue
      Exec.rm(paths[i])
      root._forgetPath(paths[i])
    }
  }

  function _removeOwnedPaths() {
    const paths = root._ownedPaths
    root._ownedPaths = []
    for (let i = 0; i < paths.length; i++) Exec.rm(paths[i])
  }

  // The capture landed: notify if asked, publish the path, release the flow.
  function _finishDelivery(delivery) {
    if (delivery === null || root._activeDelivery !== delivery) return
    if (delivery.flowId !== root._activeFlow) return
    root._activeDelivery = null
    // A saved file is the user's and leaves this flow's ownership. A
    // clipboard-only temp stays owned while the toast can still use it; the
    // toast callback deletes it when it expires without an action.
    if (delivery.config.saveToDisk) root._forgetPath(delivery.path)
    if (delivery.config.showNotification) root._notifyDone(delivery)
    root.lastPath = delivery.config.saveToDisk ? delivery.path : ""
    root.captured(root.lastPath)
    root._releaseFlow(delivery.flowId)
    gc()
  }

  function _failDelivery(delivery, reason) {
    if (delivery === null || root._activeDelivery !== delivery) return
    if (delivery.flowId !== root._activeFlow) return
    root._activeDelivery = null
    // The delivery reached the clipboard stage and did not complete, which
    // is a different failure from the capture itself failing: the frame is
    // on disk (if it was ever saved) and only the paste is missing.
    if (delivery.config.saveToDisk) root._forgetPath(delivery.path)
    else root._removeJobPaths(delivery.path, "")
    root._daemonNotify("Screenshot", reason)
    root._releaseFlow(delivery.flowId)
    gc()
  }

  function _abortPendingAnnotate(reason) {
    const pending = root._pendingAnnotate
    if (pending === null) return false
    root._pendingAnnotate = null
    // The deferred temp is discarded and lastPath rolls back, so the shot
    // is gone even though a file was written.
    if (pending.temp !== "") Exec.rm(pending.temp)
    root._forgetPath(pending.temp)
    root.lastPath = pending.prev
    root._releaseFlow(pending.flowId)
    if (reason !== "") root._daemonNotify("Screenshot", reason)
    return true
  }

  function _abortSuppliedFlow(id) {
    if (ShotLib.flowLive(Number(id) || 0, root._activeFlow)) {
      root._cancelActiveFlow("abandoned-by-caller")
    }
  }

  // SIGKILL to the process group, then the object. A child that outlives a
  // cancel is the failure this exists to prevent, and a capture that leaves a
  // `magick` holding a 4K PNG open is visible in `ps` long after.

  // A live flow torn down: the user locked the session, a screen vanished,
  // a caller walked away, or the process is going away. The line is
  // reported once, at the top, with everything that was in flight at the
  // time - because the question after a cancel is "what did it cancel",
  // and the answer is a list of the parts that were running, not a list of
  // the parts that were null.
  // Stop the timers every live flow holds and clear the state that only a
  // running decode needs. Both the cancel path and the loud-failure path
  // start with exactly this.
  function _stopFlowTimers() {
    grabWatchdog.stop()
    decodeTimer.stop()
    frameTimer.stop()
    root._pendingFinish = null
    root._decodeAttempts = 0
  }

  function _cancelActiveFlow(reason) {
    const id = root._activeFlow
    if (id === 0) return
    root._stopFlowTimers()
    root._activeJob = 0
    root._activeDelivery = null
    if (root._cropProcess !== null) {
      const cropJob = root._cropJob
      ProcControl.kill(root._cropProcess, "crop")
      root._cropProcess = null
      root._cropJob = null
      if (cropJob !== null) root._removeJobPaths(cropJob.path, cropJob.cropTo)
    }
    if (root._mkdirProcess !== null) {
      ProcControl.kill(root._mkdirProcess, "mkdir")
      root._mkdirProcess = null
    }
    if (root._sourceStatProcess !== null) {
      ProcControl.kill(root._sourceStatProcess, "sourceStat")
      root._sourceStatProcess = null
    }
    const copies = root._copyProcesses.slice()
    root._copyProcesses = []
    for (let i = 0; i < copies.length; i++) ProcControl.kill(copies[i], "copy")
    if (root._editorRequest !== 0) {
      const request = root._editorRequest
      root._editorRequest = 0
      // The view goes before the bookkeeping: noteCancelled() forgets the
      // request itself, and a forgotten request is no longer releasable,
      // so a cancel that ran the bookkeeping first would leave an editor
      // mapped with nothing tracking it.
      AnnotationActions.close(request)
      Registry.call("screenshots", "noteCancelled", root._editorUid)
    }
    if (root._pendingAnnotate !== null) {
      const pending = root._pendingAnnotate
      root._pendingAnnotate = null
      Exec.rm(pending.temp)
      root._forgetPath(pending.temp)
      root.lastPath = pending.prev
    }
    root._destroyPicker()
    root._destroyWindow()
    if (root._regionRequest !== 0) {
      Services.Tools.closeRegion(root._regionRequest)
      root._regionRequest = 0
    }
    root._liveRegion = null
    root._pendingPick = null
    root._pendingCrop = null
    root._activeJob = 0
    root._releaseShot()
    shotWin.frameProbe.source = ""
    root._grabResult = null
    root._discardRegionSeed()
    root._removeOwnedPaths()
    root._releaseFlow(id)
  }

  // Editor callbacks through the Registry (the coupling stays
  // service <- editor one-directional: the editor calls in, the service
  // never calls out). Either way the deferred runtime temp is consumed
  // and deleted: annotated saves keep the final file, everything else
  // restores the previous shot. Either answer also drops the request: the
  // editor closes itself from here, so the controller is told to abandon
  // the tracking rather than to destroy a view that is already on its way
  // out.
  function _forgetEditorRequest() {
    if (!ShotLib.requestLive(root._editorRequest, root._editorRequest)) return
    AnnotationActions.abandon(root._editorRequest)
    root._editorRequest = 0
  }

  // Whether `uid` is the editor answer this flow is still waiting for.
  function _ownsEditorAnswer(uid) {
    return Number(uid) === root._editorUid && root._editorUid >= 0
  }

  // The editor answered. Four outcomes, all of them transitions, and they
  // are the difference between "the user has a screenshot" and "the user
  // dismissed a dialog": a save with a path, a save with no path (the
  // editor closed without writing), a save somewhere other than the path
  // this flow reserved, and a cancel. Only the first publishes.
  function noteSaved(uid, path) {
    if (!root._ownsEditorAnswer(uid)) return false
    const p = String(path ?? "")
    const pend = root._pendingAnnotate
    root._pendingAnnotate = null
    root._editorOpen = false
    root._forgetEditorRequest()
    root._editorUid = -1
    if (pend !== null) {
      Exec.rm(pend.temp)
      root._forgetPath(pend.temp)
    }
    if (p === "") {
      // An empty path is an editor that closed over its own Save As. The
      // file was never written, so `lastPath` keeps whatever it was and no
      // `captured` fires - the deferred temp is already gone.
      root._releaseFlow(Number(uid))
      return pend !== null
    }
    if (pend !== null && p !== pend.final) {
      // Saved somewhere the flow did not reserve. The file exists and is
      // the user's, so nothing is deleted; the flow still releases, because
      // the reserved temp has been consumed and there is nothing left to
      // wait for.
      root._releaseFlow(Number(uid))
      return false
    }
    root.lastPath = p
    root.captured(p)
    root._releaseFlow(Number(uid))
    return true
  }

  function noteCancelled(uid) {
    if (!root._ownsEditorAnswer(uid)) return false
    const pend = root._pendingAnnotate
    root._pendingAnnotate = null
    root._editorOpen = false
    root._forgetEditorRequest()
    const flowId = Number(uid)
    root._editorUid = -1
    if (pend !== null) {
      Exec.rm(pend.temp)
      root._forgetPath(pend.temp)
    }
    // A discard is a user action, not a failure: the deferred temp is dropped
    // and lastPath rolls back, which is the difference between "the user has a
    // screenshot" and "the user dismissed a dialog".
    root.lastPath = pend !== null ? pend.prev : root.lastPath
    root._releaseFlow(flowId)
    return true
  }

  // One pending start. A capture that arrives before the runtime directory
  // exists parks here rather than guessing, so the wait is bounded to one
  // call.
  function _queueStart(callback) {
    if (root._queuedStart !== null) return false
    root._queuedStart = callback
    return true
  }

  // The runtime directory gates the first capture; the orphan sweep runs
  // in the background as best-effort, so a slow sweep is not a slow first
  // screenshot.
  function _initRuntime() {
    const current = Quickshell.processId
    const mkdirScript = "set -eu; rt=" + ShotLib.sq(Paths.vibraniumRuntime)
      + "; mkdir -p -- \"$rt/screenshots-" + current + "\""
    const sweepScript = "set -eu; rt=" + ShotLib.sq(Paths.vibraniumRuntime)
      + "; for d in \"$rt\"/screenshots-*; do [ -d \"$d\" ] || continue; "
      + "pid=${d##*-}; [ \"$pid\" = \"" + current + "\" ] && continue; "
      + "kill -0 \"$pid\" 2>/dev/null || rm -rf -- \"$d\"; done"
    const sweepArgv = Exec.setsidTimeoutCmd(["sh", "-c", sweepScript], 15)
    const sweepProc = jobComp.createObject(root, { command: sweepArgv })
    if (sweepProc !== null) {
      sweepProc.exited.connect((code) => { sweepProc.destroy() })
      sweepProc.running = true
    }
    const argv = Exec.setsidTimeoutCmd(["sh", "-c", mkdirScript], 15)
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      root._runtimeFailed = true
      root._daemonNotify("Screenshot", "Runtime directory initialization failed")
      return
    }
    root._startupProcess = proc
    proc.exited.connect((code) => {
      proc.destroy()
      if (root._startupProcess === proc) root._startupProcess = null
      if (code !== 0) {
        root._runtimeFailed = true
        root._queuedStart = null
        root._daemonNotify("Screenshot", "Runtime directory initialization failed")
        return
      }
      root._runtimeReady = true
      const queued = root._queuedStart
      root._queuedStart = null
      if (typeof queued === "function") queued()
    })
    proc.running = true
  }

  Component.onCompleted: {
    IpcRouter.register("screenshots", root, {
      "screenshots.capture": function (a) {
        // `sub` is optional in the catalog grammar. The handler's parameter
        // is a typed string, so a missing SUBTARGET must arrive as "" rather
        // than undefined; screen and region otherwise fail before the target
        // is even read.
        return ipc.capture(a.TARGET, (a.flags || []).join(" "),
          String(a.SUBTARGET ?? ""))
      },
      "screenshots.picker": function () { return ipc.picker() },
      "screenshots.annotate": function (a) { return ipc.annotate(a.path) },
      "screenshots.last": function () { return ipc.last() },
      "screenshots.status": function () { return ipc.status() },
      "screenshots.ping": function () { return ipc.ping() }
    })
    Registry.register("screenshots", { noteSaved: root.noteSaved, noteCancelled: root.noteCancelled })
    root._initRuntime()
  }

  Component.onDestruction: {
    IpcRouter.unregister("screenshots", root)
    root._cancelActiveFlow("shutdown")
    SurfaceClaim.releaseOwner(root)
    if (root._startupProcess !== null) {
      ProcControl.kill(root._startupProcess, "startup")
      root._startupProcess = null
    }
    Registry.unregister("screenshots")
  }

  // Epoch milliseconds identify a capture without a per-session counter.
  function _nextStem() {
    return ShotLib.fileStem()
  }

  property var _activeShot: null

  // Region selection (spec 11). The selector itself is an on-demand view
  // behind the neutral contract; what stays here is the flow state around
  // it - the seed file, the live grab job and the accepted regions that
  // flow back into the shot-window pipeline as crops. One at a time, like
  // captures.
  property var _regionSeed: null
  property var _liveRegion: null
  property var _pendingCrop: null  // logical { x, y, w, h }, consumed by _finish

  // Echo guard: a shortcut trigger occasionally fires twice within
  // milliseconds. 100ms drops the echo but passes a human re-press and the
  // picker's immediate continuation into another verb. Keyed by verb:
  // openPicker(), openRegionSelect() and capture() are three distinct
  // intents even when they land back-to-back.
  property var _lastStartMs: Object.create(null)

  // echoGuard owns the window; this only stores the accepted stamp under
  // the verb that was accepted.
  function _debounced(what) {
    const now = Date.now()
    if (ShotLib.echoGuard(now, root._lastStartMs[what] || 0, 100)) return true
    root._lastStartMs[what] = now
    return false
  }

  function _destroyPicker() {
    if (!ShotLib.requestLive(root._pickerRequest, root._pickerRequest)) return
    AnnotationActions.close(root._pickerRequest)
    root._pickerRequest = 0
  }

  // The window selector is released the same way the picker is: the request
  // id is the only handle this service keeps, and closing it is what tears
  // the surface down.
  function _destroyWindow() {
    if (!ShotLib.requestLive(root._windowRequest, root._windowRequest)) return
    AnnotationActions.close(root._windowRequest)
    root._windowRequest = 0
  }

  // The seed frame is on disk and the selector is opening over it. This is
  // the point where the flow stops being a capture and becomes a
  // conversation with the user.
  function _openRegionSeed(job) {
    if (Number(job.flowId) !== root._activeFlow || !root._screenValid(job.screen)
      || !root._ownedPaths.includes(String(job.path))) {
      root._removeJobPaths(job.path, "")
      root._releaseFlow(Number(job.flowId))
      return
    }
    const seed = {
      id: job.id, jobId: job.jobId, path: job.path, url: Paths.toFileUrl(job.path),
      frameW: job.frameW, frameH: job.frameH, screen: job.screen,
      config: job.config, flowId: job.flowId
    }
    const opened = Services.Tools.requestRegion({
      screen: seed.screen, url: seed.url, frameW: seed.frameW, frameH: seed.frameH,
      immediate: false, jobId: seed.jobId, flowId: seed.flowId
    })
    if (!opened.ok) {
      root._removeJobPaths(seed.path, "")
      root._daemonNotify("Screenshot", "Region selector unavailable")
      root._releaseFlow(seed.flowId)
      return
    }
    root._regionSeed = seed
    root._regionRequest = opened.id
  }

  // Resolve one capture's delivery choices. `plain` suppresses the annotator,
  // `save` forces a disk file, and `copy` is accepted even though a capture is
  // always published to the clipboard. Everything else follows the stored
  // settings.
  function _captureConfig(flags) {
    const set = flags !== undefined && flags !== null ? flags : {}
    const annotate = set.plain === true ? false : root.autoAnnotate
    const saved = set.save === true ? true : (annotate ? true : root._saveSetting)
    return {
      fileType: root.fileType,
      saveToDisk: saved,
      autoAnnotate: annotate,
      showNotification: root.showNotification,
      copyToClipboard: true
    }
  }

  // The live branch: the selector grabs its own frame, so the service's
  // shot window is not involved at all and the frame has no size until the
  // selector reports one.
  function _openLiveRegion(target, flags) {
    root._jobSeq++
    const jobId = root._jobSeq
    root._activeJob = jobId
    const opened = Services.Tools.requestRegion({
      screen: target, url: "", frameW: 0, frameH: 0,
      immediate: true, jobId: jobId, flowId: root._activeFlow
    })
    if (!opened.ok) {
      root._activeJob = 0
      root._releaseFlow(root._activeFlow)
      return false
    }
    root._liveRegion = {
      jobId: jobId, flowId: root._activeFlow, screen: target,
      config: root._captureConfig(flags)
    }
    root._regionRequest = opened.id
    return true
  }

  // Editor instance sequence: pairs annotate() opens with editor requests.
  property int _editorSeq: 0

  // The picker is a toggle, so a second call is a dismissal rather than a
  // second capture. The region selector is the same: either entry point
  // dismisses whichever selection surface is already up, so a shortcut
  // pressed over an open picker never looks dead.
  function openPicker() {
    if (!root._runtimeReady) {
      if (root._runtimeFailed) return false
      return root._queueStart(() => root.openPicker())
    }
    if (root._pickerRequest !== 0) {
      const flowId = root._activeFlow
      root._destroyPicker()
      root._releaseFlow(flowId)
      return true
    }
    if (root._pendingPick !== null) {
      const flowId = root._pendingPick.flowId
      root._pendingPick = null
      root._releaseFlow(flowId)
      return true
    }
    if (root._windowRequest !== 0) {
      const flowId = root._activeFlow
      root._destroyWindow()
      root._releaseFlow(flowId)
      return true
    }
    if (root._regionRequest !== 0 || root._liveRegion !== null) {
      root._cancelActiveFlow("toggle-dismissed")
      return true
    }
    if (root._debounced("picker")) return false
    const flowId = root._claimFlow("picker")
    if (flowId === 0) return false
    const s = root._targetScreen()
    if (!s) {
      root._releaseFlow(flowId)
      return false
    }
    const opened = AnnotationActions.request("picker", { screen: s })
    if (!opened.ok) {
      root._releaseFlow(flowId)
      return false
    }
    root._pickerRequest = opened.id
    // The picker gates its window mode on the live projection, and a fetch
    // issued before the compositor's IPC was ready leaves every at/size at
    // 0. Refresh on open so the first paint already has real geometry.
    root._refreshWindowChoices()
    return true
  }

  // One router for every annotation outcome. A result is matched against
  // the request the service is holding, so an answer for a request it
  // already released - a view that outlived its flow - is dropped instead
  // of running against the flow that replaced it.
  function _onViewSettled(id, outcome) {
    if (id === root._pickerRequest) root._pickerOutcome(id, outcome)
    else if (id === root._windowRequest) root._windowOutcome(id, outcome)
    else if (id === root._regionRequest) root._regionOutcome(id, outcome)
    else if (id === root._editorRequest) root._editorOutcome(id, outcome)
  }

  // A choice arms the next step rather than running it: the picker goes
  // first, and the pending pick waits for the compositor to report that
  // surface unmapped (see _awaitPickerUnmap). Running it on the next tick
  // instead grabs a frame with the selector still in it.
  function _runPendingPick() {
    const pending = root._pendingPick
    root._pendingPick = null
    if (pending === null) return
    if (pending.flowId !== root._activeFlow || !root._screenValid(pending.screen)) {
      root._releaseFlow(pending.flowId)
      return
    }
    if (pending.mode === "region") root.openRegionSelect(pending.screen, pending.flowId, true)
    else if (pending.mode === "screen") root.capture(pending.mode, pending.screen, pending.flowId)
    else if (pending.mode === "window") root._startWindowCapture(pending.screen, pending.flowId)
    else if (pending.mode === "window-shot") {
      const source = root._windowCaptureSource(pending.address)
      if (source === null) {
        root._daemonNotify("Screenshot", "Selected window is unavailable")
        root._releaseFlow(pending.flowId)
        return
      }
      root._pendingAnnotate = null
      root._armShot(pending.screen, "window", true, null, source)
    }
  }

  function _windowCaptureSource(address) {
    if (address === "") return null
    const windows = Hyprland.toplevels.values
    for (let i = 0; i < windows.length; i++) {
      const window = windows[i]
      if (String(window.address) === address) return window.wayland ?? null
    }
    return null
  }

  function _pickerOutcome(id, outcome) {
    if (id !== root._pickerRequest) return
    const code = String(outcome.code)
    if (code === "chosen") {
      const request = AnnotationActions.spec(id)
      const pickerScreen = request !== null ? request.screen : root._targetScreen()
      const flowId = root._activeFlow
      root._pendingPick = { mode: String(outcome.mode), screen: pickerScreen, flowId: flowId }
      root._awaitPickerUnmap(flowId)
      root._destroyPicker()
      return
    }
    // Window picked inside the picker surface. Same window-shot handoff the
    // standalone selector uses; here the picker itself is what unmaps, so it
    // waits on its own namespace before the frame is grabbed.
    if (code === "windowShot") {
      const request = AnnotationActions.spec(id)
      const screen = request !== null ? request.screen : root._targetScreen()
      const flowId = root._activeFlow
      const address = String(outcome.address ?? "")
      if (screen === null || screen === undefined || !root._screenValid(screen)
        || address === "" || flowId === 0) {
        return
      }
      root._pendingPick = { mode: "window-shot", screen: screen, flowId: flowId, address: address }
      root._awaitPickerUnmap(flowId, AnnotationActions.pickerLayerNamespace)
      root._destroyPicker()
      return
    }
    if (code === "regionShot") {
      const request = AnnotationActions.spec(id)
      const flowId = root._activeFlow
      if (flowId === 0 || request === null || !root._screenValid(request.screen)) {
        root._destroyPicker()
        root._releaseFlow(flowId)
        return
      }
      const jobId = ++root._jobSeq
      root._activeJob = jobId
      root._saveLiveRegion(outcome, {
        jobId: jobId, flowId: flowId, screen: request.screen, config: root._captureConfig()
      }, () => root._destroyPicker())
      return
    }
    if (code === "failed") root._daemonNotify("Screenshot", String(outcome.reason ?? ""))
    if (code === "cancelled" || code === "closed" || code === "failed") {
      const flowId = root._activeFlow
      root._destroyPicker()
      root._releaseFlow(flowId)
    }
  }

  property var _pendingPick: null

  // The capturable windows on `screen`'s active workspace as one live
  // projection. The capture picker gates its window mode on it, the native
  // selector draws its rects from it, and the pending-pick edge re-reads it
  // so the state the user acted on is the state that runs. This function
  // only supplies the compositor facts; ShotLib.windowChoices owns the
  // decision.
  function windowChoices(screen) {
    const target = screen !== null && screen !== undefined ? screen : root._targetScreen()
    let monitor = null
    try {
      monitor = target !== null && target !== undefined ? Hyprland.monitorFor(target) : null
    } catch (e) { monitor = null }
    const monX = monitor !== null && monitor !== undefined ? Number(monitor.x) || 0 : 0
    const monY = monitor !== null && monitor !== undefined ? Number(monitor.y) || 0 : 0
    const monId = monitor !== null && monitor !== undefined ? Number(monitor.id) : -1
    let workspaceId = -1
    if (monitor !== null && monitor !== undefined
      && monitor.activeWorkspace !== null && monitor.activeWorkspace !== undefined
      && monitor.activeWorkspace.id !== undefined) {
      workspaceId = Number(monitor.activeWorkspace.id)
    } else {
      const focused = Hyprland.focusedWorkspace
      if (focused !== null && focused !== undefined && focused.id !== undefined) {
        workspaceId = Number(focused.id)
      }
    }
    const vals = Hyprland.toplevels !== null && Hyprland.toplevels !== undefined
      ? (Hyprland.toplevels.values ?? []) : []
    const borderPx = Math.max(0, Math.round(Number(HyprlandSettings.value("hypr.general.border_size")) || 0))
    const border = HyprlandSettings.value("hypr.decoration.border_part_of_window") === true
      ? borderPx : 0
    const outW = target !== null && target !== undefined ? Number(target.width) || 0 : 0
    const outH = target !== null && target !== undefined ? Number(target.height) || 0 : 0
    const records = root._windowStack ?? ShotLib.windowRecords(vals)
    return ShotLib.windowChoices(records, monX, monY, monId,
      workspaceId, outW, outH, border)
  }

  // Both selector surfaces read the projection above, and Hyprland only
  // refreshes a toplevel's lastIpcObject on demand. Keep the facts moving
  // while either surface is mapped so a workspace switch, an un-fullscreen
  // or a window opening or closing reaches the open UI.
  readonly property bool windowChoicesLive: root._pickerRequest !== 0
    || root._windowRequest !== 0
  property var _windowStack: null

  onWindowChoicesLiveChanged: {
    if (root.windowChoicesLive) return
    windowStackSocket.connected = false
    root._windowStack = null
  }

  // Quickshell updates existing toplevels in place. Read the ordered
  // response directly to keep the compositor's stacking order.
  Socket {
    id: windowStackSocket

    path: Hyprland.requestSocketPath
    onConnectedChanged: {
      if (!connected) return
      windowStackSocket.write("j/clients")
      windowStackSocket.flush()
    }

    parser: StdioCollector {
      waitForEnd: false
      onDataChanged: {
        if (!root.windowChoicesLive) return
        let clients
        try {
          clients = JSON.parse(text)
        } catch (_error) {
          return
        }
        if (!Array.isArray(clients)) return
        root._windowStack = clients.map(client => ShotLib.windowRecord({
          lastIpcObject: client,
          address: String(client.address ?? "").replace(/^0x/i, "")
        }))
        windowStackSocket.connected = false
      }
    }
  }

  function _refreshWindowChoices() {
    Hyprland.refreshToplevels()
    Hyprland.refreshMonitors()
    Hyprland.refreshWorkspaces()
    if (root.windowChoicesLive && windowStackSocket.path !== "") windowStackSocket.connected = true
  }

  Timer {
    interval: 250
    repeat: true
    running: root.windowChoicesLive
    onTriggered: root._refreshWindowChoices()
  }

  // "window" from the picker, decided at the pending-pick edge against the
  // same live projection the picker gated on. Nothing to shoot (or a
  // fullscreen window) cancels the flow; a selectable window always opens
  // the selector, even when it is the only one, so the user picks it
  // explicitly. The re-read is what makes the action and the state it was
  // based on agree when they changed while the picker was closing.
  function _startWindowCapture(screen, flowId) {
    if (flowId !== root._activeFlow || !root._screenValid(screen)) {
      root._releaseFlow(flowId)
      return false
    }
    if (root.windowChoices(screen).state !== "select") {
      root._releaseFlow(flowId)
      return false
    }
    return root._openWindowPicker(screen, flowId)
  }

  // A direct focused-window shot: `rect` is already the border-expanded
  // output-local crop the selector would emit, and no selector surface was
  // opened, so there is no unmap wait. The privacy dots hide for the same
  // reason they hide behind the selector.
  function _beginWindowShot(screen, flowId, rect, flags) {
    if (rect === null || rect === undefined || !(rect.w > 1 && rect.h > 1)) {
      root._releaseFlow(flowId)
      return false
    }
    root.windowCaptureActive = true
    root._pendingCrop = { x: rect.x, y: rect.y, w: rect.w, h: rect.h }
    if (!root.capture("window", screen, flowId, true, true, flags)) {
      root.windowCaptureActive = false
      root._pendingCrop = null
      root._releaseFlow(flowId)
      return false
    }
    return true
  }

  // The active toplevel, or the model's activated entry if the dedicated
  // property has not caught up yet. The window model is updated by events;
  // a window focused from outside the shell can arrive there before the
  // active pointer does, and Thunar is one client where that gap is visible.
  function _focusedToplevel() {
    const active = Hyprland.activeToplevel
    if (active !== null && active !== undefined) return active
    const vals = Hyprland.toplevels !== null && Hyprland.toplevels !== undefined
      ? (Hyprland.toplevels.values ?? []) : []
    for (let i = 0; i < vals.length; i++) {
      const t = vals[i]
      if (t !== null && t !== undefined && t.activated === true) return t
    }
    return null
  }

  // The border-expanded output-local rect of one window record, on the
  // screen it occupies, or null when the compositor has not reported usable
  // geometry. Fullscreen is deliberately not filtered: the direct shot
  // shoots it as a window.
  function _windowTargetForRecord(record) {
    if (record === null || record === undefined) return null
    // A record whose dedicated monitor property has not been reported yet
    // still has a screen: the focused output is the one it was activated on.
    if (record.monitor < 0) {
      const focused = Hyprland.focusedMonitor
      if (focused !== null && focused !== undefined) record.monitor = Number(focused.id)
    }
    const screen = root._screenForMonitor(record.monitor)
    if (screen === null) return null
    const m = Hyprland.monitorFor(screen)
    if (m === null || m === undefined) return null
    const borderPx = Math.max(0,
      Math.round(Number(HyprlandSettings.value("hypr.general.border_size")) || 0))
    const border = HyprlandSettings.value("hypr.decoration.border_part_of_window") === true
      ? borderPx : 0
    const rects = ShotLib.windowRects([record], Number(m.x) || 0, Number(m.y) || 0,
      record.monitor, null, Number(screen.width) || 0, Number(screen.height) || 0,
      border)
    if (rects.length === 0) return null
    return { screen: screen, rect: rects[0] }
  }

  // The id of the workspace the user is currently viewing, or null when it
  // cannot be determined. Used to refuse a focused window that lives on a
  // different workspace.
  function _currentWorkspaceId() {
    const focused = Hyprland.focusedMonitor
    if (focused !== null && focused !== undefined
      && focused.activeWorkspace !== null && focused.activeWorkspace !== undefined
      && focused.activeWorkspace.id !== undefined) {
      return Number(focused.activeWorkspace.id)
    }
    const w = Hyprland.focusedWorkspace
    if (w !== null && w !== undefined && w.id !== undefined) return Number(w.id)
    return null
  }

  // The focused toplevel's target from the model. Null means "ask the
  // compositor": the dedicated active toplevel can be absent while the
  // model itself is populated. A focused window on another workspace is not
  // a target for `capture window current` on this one.
  function _focusedWindowTarget() {
    const t = root._focusedToplevel()
    if (t === null || t === undefined) return null
    const rec = ShotLib.windowRecord(t)
    const ws = root._currentWorkspaceId()
    if (rec !== null && rec.workspaceId !== null && ws !== null
      && rec.workspaceId !== ws) return null
    return root._windowTargetForRecord(rec)
  }

  // `hyprctl activewindow -j` returns a client IPC object. Wrap it in the
  // toplevel shape windowRecord reads, so the direct path shares geometry,
  // border and screen handling with the selector. A window focused on another
  // workspace is not a target for `capture window current` on this one.
  function _focusedWindowTargetFromIpc(info) {
    if (info === null || info === undefined || typeof info !== "object"
      || Array.isArray(info) || String(info.address ?? "") === "") return null
    const ws = root._currentWorkspaceId()
    if (info.workspace !== null && info.workspace !== undefined
      && info.workspace.id !== undefined && ws !== null
      && Number(info.workspace.id) !== ws) return null
    return root._windowTargetForRecord(ShotLib.windowRecord({
      address: info.address,
      lastIpcObject: info
    }))
  }

  // The focused-window query is asynchronous: `activewindow` is the
  // compositor's authority even when Quickshell's active-toplevel property
  // is null. One probe at a time; a flow that starts while it runs wins and
  // this answer is dropped.
  function _probeFocusedWindow(flags) {
    if (root._focusProbe !== null) return false
    const proc = jobComp.createObject(root, {
      command: ["hyprctl", "activewindow", "-j"]
    })
    if (proc === null) return false
    root._focusProbe = proc
    focusProbeWatchdog.restart()
    proc.exited.connect((code) => {
      focusProbeWatchdog.stop()
      const out = proc.stdout ? String(proc.stdout.text || "") : ""
      proc.destroy()
      if (root._focusProbe === proc) root._focusProbe = null
      if (code !== 0) {
        root._daemonNotify("Screenshot", "Focused-window query failed")
        return
      }
      let info = null
      try { info = JSON.parse(out) } catch (ignored) { info = null }
      const target = root._focusedWindowTargetFromIpc(info)
      if (target === null) {
        return
      }
      // A different capture may have claimed the flow while the query ran.
      if (root._flow !== "") return
      const flowId = root._claimFlow("window", true)
      if (flowId === 0) return
      root._beginWindowShot(target.screen, flowId, target.rect, flags)
    })
    proc.running = true
    return true
  }

  // `screenshots capture window current`: the focused window, no selector.
  // The model answers when it can; otherwise the hyprctl probe answers
  // asynchronously. A refused flow stays synchronous, while a missing
  // window arrives as a notification rather than an immediate IPC error.
  function captureFocusedWindow(flags) {
    if (!root._runtimeReady) {
      if (root._runtimeFailed) return false
      return root._queueStart(() => root.captureFocusedWindow(flags))
    }
    if (root._flow !== "") return false
    root._refreshWindowChoices()
    const target = root._focusedWindowTarget()
    if (target !== null) {
      const flowId = root._claimFlow("window", true)
      if (flowId === 0) return false
      return root._beginWindowShot(target.screen, flowId, target.rect, flags)
    }
    return root._probeFocusedWindow(flags)
  }

  // `screenshots capture window`: the native selector, skipping the three-mode
  // picker. No selectable window is a no-window answer rather than an empty
  // overlay.
  function openWindowSelect(screen) {
    if (!root._runtimeReady) {
      if (root._runtimeFailed) return false
      return root._queueStart(() => root.openWindowSelect(screen))
    }
    if (root._flow !== "") return false
    const target = screen !== null && screen !== undefined ? screen : root._targetScreen()
    if (!root._screenValid(target)) return false
    // The compositor only refreshes a toplevel's geometry on demand. An IPC
    // call after boot would otherwise read an empty projection and refuse a
    // workspace that has windows.
    root._refreshWindowChoices()
    if (root.windowChoices(target).state !== "select") return "no-window"
    const flowId = root._claimFlow("window")
    if (flowId === 0) return false
    return root._openWindowPicker(target, flowId)
  }

  // The native window selector, opened after the capture picker chose
  // "window". Its request carries the picker's screen; the chosen rect comes
  // back as window-logical output-local pixels and is then cut out of a
  // fullscreen frame.
  function _openWindowPicker(screen, flowId) {
    if (flowId !== root._activeFlow || !root._screenValid(screen)) {
      root._releaseFlow(flowId)
      return false
    }
    const opened = AnnotationActions.request("window", { screen: screen })
    if (!opened.ok) {
      root._daemonNotify("Screenshot", "Window selector unavailable")
      root._releaseFlow(flowId)
      return false
    }
    root._windowRequest = opened.id
    root.windowCaptureActive = true
    root._refreshWindowChoices()
    return true
  }

  // Keep selector teardown ahead of screenshot delivery and the editor.
  function _windowOutcome(id, outcome) {
    if (id !== root._windowRequest) return
    const code = String(outcome.code)
    if (code === "chosen") {
      const request = AnnotationActions.spec(id)
      const screen = request !== null ? request.screen : null
      const flowId = root._activeFlow
      const address = String(outcome.address ?? "")
      root._destroyWindow()
      if (screen === null || !root._screenValid(screen)
        || address === "" || flowId === 0) {
        root._releaseFlow(flowId)
        return
      }
      root._pendingPick = {
        mode: "window-shot", screen: screen, flowId: flowId, address: address
      }
      root._awaitPickerUnmap(flowId, AnnotationActions.windowLayerNamespace)
      return
    }
    if (code === "cancelled" || code === "closed") {
      const flowId = root._activeFlow
      root._destroyWindow()
      root._releaseFlow(flowId)
    }
  }

  // The picker/window handoff gate. A layer surface that unmaps is not out of
  // the picture at that moment: the compositor's own `layersOut` fade keeps
  // painting the surface it is animating out, and every next stage grabs a
  // frame right after the surface is destroyed (the screen capture through
  // the shot window, the region selector through its own live view). Both
  // selector namespaces therefore carry a `no_anim` layer rule - without it
  // the selector is baked into the very frame it chose a target for - and
  // the pending pick runs only once the compositor reports that surface
  // unmapped, plus one frame for the output to be painted without it.
  //
  // `pickerUnmapMs` bounds the wait for a compositor that never reports the
  // unmap, where the handoff proceeds rather than stalling. The flow id is
  // the guard: _releaseFlow clears it, so a cancelled handoff cannot start a
  // capture from a late event.
  readonly property int pickerUnmapMs: 250
  readonly property int pickerSettleMs: 40
  property int _pickerUnmapFlow: 0
  // Which surface the handoff is waiting for. The picker and the window
  // selector are different namespace classes, so a `closelayer` for one must
  // not settle the other's handoff.
  property string _pickerUnmapNamespace: ""

  Timer {
    id: pickerUnmapTimer

    interval: root.pickerUnmapMs
    onTriggered: root._settlePickerUnmap()
  }

  // The activewindow probe must never stall a capture. If hyprctl does not
  // exit within the timeout, the watchdog kills it and drops the probe so
  // the focused-window flow can fail cleanly instead of waiting forever.
  Timer {
    id: focusProbeWatchdog

    interval: root.focusProbeTimeoutMs
    repeat: false
    running: false
    onTriggered: {
      if (root._focusProbe !== null) {
        ProcControl.kill(root._focusProbe, "focus probe")
        root._focusProbe = null
      }
    }
  }

  function _awaitPickerUnmap(flowId, namespace) {
    root._pickerUnmapFlow = flowId
    root._pickerUnmapNamespace = String(namespace ?? AnnotationActions.pickerLayerNamespace)
    pickerUnmapTimer.interval = root.pickerUnmapMs
    pickerUnmapTimer.restart()
  }

  // The unmap is reported, but the output still holds the frame that was
  // composited with the picker in it. One frame's settle, then the handoff.
  function _pickerUnmapped() {
    if (root._pickerUnmapFlow === 0) return
    pickerUnmapTimer.interval = root.pickerSettleMs
    pickerUnmapTimer.restart()
  }

  function _settlePickerUnmap() {
    pickerUnmapTimer.stop()
    const flowId = root._pickerUnmapFlow
    root._pickerUnmapFlow = 0
    if (flowId === 0 || flowId !== root._activeFlow) return
    root._runPendingPick()
  }

  // The compositor unmapped a layer surface. Only the handoff armed by
  // _awaitPickerUnmap waits on it, and only for that selector's namespace.
  Connections {
    target: Hyprland

    function onRawEvent(event) {
      if (root._pickerUnmapFlow === 0) return
      if (String(event.name) !== "closelayer") return
      if (String(event.data).trim() !== root._pickerUnmapNamespace) return
      root._pickerUnmapped()
    }
  }

  // Open the annotator over a finished shot. File mode (path given) or
  // last-shot mode (path empty). The editor is a fullscreen overlay, so
  // it needs the target screen like the region selector does. Deferred
  // captures hand it the final save path plus the disk flag; direct
  // opens use Save As. One editor at a time: a second
  // Exclusive overlay fights the first for focus and configure.
  //
  // The probe below is a child because Quickshell 0.3.1 has no stat
  // primitive: `test -f && test -r` answers "is this a readable regular
  // file" in one fork, and a non-zero exit here becomes the user's "Image
  // not found" toast. A file that is present but unreadable also exits
  // non-zero, which is why `readable` and not only the code are the
  // answer - the two are different mistakes with the same symptom.
  function _statRegularFile(path, done) {
    const argv = Exec.setsidTimeoutCmd(["sh", "-c",
      "test -f \"$1\" && test -r \"$1\"", "sh", path], 2)
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      done(false)
      return
    }
    root._sourceStatProcess = proc
    proc.exited.connect(code => {
      if (root._sourceStatProcess !== proc) {
        proc.destroy()
        return
      }
      proc.destroy()
      root._sourceStatProcess = null
      done(code === 0)
    })
    proc.running = true
  }

  function _createEditor(target, flowId) {
    const pend = root._pendingAnnotate
    if (pend !== null && Number(pend.flowId) !== flowId) {
      root._releaseFlow(flowId)
      return false
    }
    const s = pend !== null ? pend.screen : root._targetScreen()
    if (!root._screenValid(s)) {
      root._releaseFlow(flowId)
      return false
    }
    const direct = pend === null
    const savePath = !direct && pend.temp === target ? pend.final : ""
    const config = pend !== null ? pend.config : {
      fileType: root.fileType, saveToDisk: true,
      autoAnnotate: root.autoAnnotate, showNotification: root.showNotification
    }
    root._editorSeq++
    const opened = AnnotationActions.request("editor", {
      shotPath: target, savePath: savePath, saveToDisk: direct ? true : config.saveToDisk,
      fileType: config.fileType, runtimeDir: root.runtimeDir, directSource: direct,
      screen: s, flowId: flowId, showNotification: config.showNotification === true
    })
    if (!opened.ok) {
      if (root._activeFlow === flowId) root._cancelActiveFlow("editor-unavailable")
      else root._releaseFlow(flowId)
      return false
    }
    root._editorRequest = opened.id
    root._editorUid = flowId
    root._editorOpen = true
    return true
  }

  // The annotator entry point. Two shapes: a path (annotate this file) and
  // no path (annotate the last shot). The path form runs two probes
  // before the editor opens - a `FileView` read and then the child `test`
  // - and both refusals report separately, because "the file is not
  // there" and "the file is there and unreadable" produce the same toast
  // and are different problems.
  function annotate(path, existingFlow) {
    if (!root._runtimeReady) {
      if (root._runtimeFailed || Number(existingFlow) > 0) return false
      return root._queueStart(() => root.annotate(path, existingFlow))
    }
    if (root.sessionLocked) {
      root._daemonNotify("Screenshot", "Screenshots are unavailable while locked")
      root._abortSuppliedFlow(existingFlow)
      return false
    }
    if (root._flow !== "" && Number(existingFlow) !== root._activeFlow) return false
    const p = String(path === undefined ? "" : path)
    const target = p !== "" ? p : root.lastPath
    if (target === "") {
      root._abortSuppliedFlow(existingFlow)
      return false
    }
    if (p !== "" && !target.startsWith("/")) {
      root._notifyError("Image path")
      root._abortSuppliedFlow(existingFlow)
      return false
    }
    if (p !== "") {
      sourceProbe.path = ""
      sourceProbe.path = target
      const ok = sourceProbe.waitForJob()
      if (!ok || !sourceProbe.loaded) {
        sourceProbe.path = ""
        root._notifyError("Image")
        root._abortSuppliedFlow(existingFlow)
        return false
      }
    }
    const suppliedFlow = Number(existingFlow) || 0
    const flowId = suppliedFlow > 0 ? suppliedFlow : root._claimFlow("editor")
    if (flowId === 0 || root._activeFlow !== flowId) {
      root._abortSuppliedFlow(suppliedFlow)
      return false
    }
    if (p === "") return root._createEditor(target, flowId)
    root._statRegularFile(target, ok => {
      if (flowId !== root._activeFlow) return
      if (!ok) {
        root._notifyError("Image")
        root._releaseFlow(flowId)
        return
      }
      root._createEditor(target, flowId)
    })
    return true
  }

  // `keepSurfaces` photographs the screen as it stands: no claim, so an open
  // menu stays in the frame. The live selector gates its dimming until the
  // frame lands, so it never paints itself into the frame it is selecting.
  function openRegionSelect(screen, existingFlow, immediate, keepSurfaces, flags) {
    if (!root._runtimeReady) {
      if (root._runtimeFailed || Number(existingFlow) > 0) return false
      return root._queueStart(() => root.openRegionSelect(screen, existingFlow, immediate, keepSurfaces, flags))
    }
    if (Number(existingFlow) > 0 && root._activeFlow !== Number(existingFlow)) return false
    if (!(Number(existingFlow) > 0)
      && (root._regionRequest !== 0 || root._liveRegion !== null
        || root._pickerRequest !== 0 || root._windowRequest !== 0
        || root._pendingPick !== null)) {
      root._cancelActiveFlow("toggle-dismissed")
      return true
    }
    if (Number(existingFlow) === 0 && immediate !== true && root._debounced("region")) return false
    const flowId = Number(existingFlow) > 0 ? Number(existingFlow) : root._claimFlow("region", keepSurfaces)
    if (flowId === 0) return false
    const target = screen !== undefined && screen !== null ? screen : root._targetScreen()
    if (!root._screenValid(target)) {
      root._releaseFlow(flowId)
      return false
    }
    if (immediate === true) return root._openLiveRegion(target, flags)
    root._armShot(target, "region-seed", false, flags)
    return true
  }

  // A window closed from outside the editor's own save and cancel paths.
  // The editor answers those through the Registry, so what is left here is
  // the cancel half of the bookkeeping plus the release of the request.
  function _editorOutcome(id, outcome) {
    if (id !== root._editorRequest) return
    if (String(outcome.code) !== "closed") return
    Registry.call("screenshots", "noteCancelled", root._editorUid)
    AnnotationActions.close(id)
    root._editorRequest = 0
  }

  function _discardRegionSeed() {
    const seed = root._regionSeed
    root._regionSeed = null
    if (seed !== null) root._removeJobPaths(seed.path, "")
  }

  function _captureSeedRegion(x, y, w, h, seed, expectedJobId) {
    if (seed === null) {
      root._discardRegionSeed()
      root._releaseFlow(root._activeFlow)
      return false
    }
    const flowId = Number(seed.flowId) || 0
    const jobId = Number(expectedJobId) || 0
    if (root._regionSeed !== seed
      || !ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) return false
    if (w <= 1 || h <= 1) {
      // A click rather than a drag. `RectMath.clampRect` below floors a
      // sub-2px rect to 1x1, so the unclamped request is what tells "the
      // selection was 0x0" apart from "the selection was 1x1 and the clamp
      // floored it".
      root._discardRegionSeed()
      root._activeJob = 0
      root._releaseFlow(flowId)
      return false
    }
    if (!root._screenValid(seed.screen)) {
      root._discardRegionSeed()
      root._activeJob = 0
      root._releaseFlow(flowId)
      root._daemonNotify("Screenshot", "Screen disconnected")
      return false
    }
    const config = seed.config
    const suffix = ShotLib.suffixFor(config.fileType)
    const defer = config.autoAnnotate
    const stem = root._nextStem()
    const cropDst = defer ? SU.joinPath(root.runtimeDir, "pending-" + stem + "." + suffix)
      : config.saveToDisk ? SU.joinPath(Paths.screenshotsDir, stem + "." + suffix)
      : SU.joinPath(root.runtimeDir, "clipboard-" + stem + "." + suffix)
    const finalPath = defer && config.saveToDisk
      ? SU.joinPath(Paths.screenshotsDir, stem + "." + suffix) : ""
    const crop = RectMath.clampRect({
      x: x, y: y, w: w, h: h
    }, seed.frameW, seed.frameH)
    root._regionSeed = null
    root._ownPath(cropDst)
    root._finishTail({
      id: seed.id, jobId: jobId, win: null, mode: "region", path: seed.path,
      crop: crop, cropTo: cropDst, defer: defer, finalPath: finalPath,
      config: config, flowId: flowId, screen: seed.screen,
      frameW: seed.frameW, frameH: seed.frameH
    })
    return true
  }

  Connections {
    target: Ui

    function onValidScreensChanged() {
      root._screenSetChanged()
    }
  }

  // The one place an annotation answer enters this file. The contract
  // fires it synchronously from the controller's own signal handler, so
  // the crop pipeline and the flow bookkeeping below still run on the tick
  // the selector or the editor produced.
  Connections {
    target: AnnotationActions

    function onSettled(id, outcome) {
      root._onViewSettled(Number(id), outcome)
    }
  }

  // The request id is the identity: the record behind it carries the job
  // and flow identity, and the seed url the seeded branch matched on.
  function _regionIdentityValid(id, seed) {
    if (!ShotLib.requestLive(id, root._regionRequest)) return false
    const request = Services.Tools.regionSpec(id)
    if (request === null) return false
    if (seed === null) {
      return ShotLib.liveRegionIdentity(root._liveRegion, request, root._activeFlow)
    }
    return ShotLib.seedRegionIdentity(seed, root._regionSeed, request, root._activeFlow)
  }

  // Releasing the request is what tears the selector down, so every
  // terminal path ends here and none of them references a view.
  function _closeRegion(id) {
    if (!ShotLib.requestLive(id, id)) return
    Services.Tools.closeRegion(id)
    if (root._regionRequest === id) root._regionRequest = 0
  }

  function _regionOutcome(id, outcome) {
    if (id !== root._regionRequest) return
    const code = String(outcome.code)
    if (code === "accepted") root._regionAccepted(id, outcome)
    else if (code === "cancelled") root._regionCancelled(id)
    else if (code === "failed") root._regionFailed(id, String(outcome.reason ?? ""))
  }

  // An accepted rect is window-logical. The live branch cuts it out of the
  // frame the selector grabbed, the seeded branch out of the seed file
  // this flow already saved; both release the selector before the crop
  // runs, because nothing else in the flow needs it.
  function _regionAccepted(id, outcome) {
    const request = Services.Tools.regionSpec(id)
    const seed = root._regionSeed
    const x = Number(outcome.x) || 0
    const y = Number(outcome.y) || 0
    const w = Number(outcome.w) || 0
    const h = Number(outcome.h) || 0
    if (root._liveRegion !== null) {
      const live = root._liveRegion
      if (!root._regionIdentityValid(id, null) || request === null
        || !root._screenValid(live.screen) || !root._screenValid(request.screen)) {
        root._closeRegion(id)
        root._liveRegion = null
        root._activeJob = 0
        root._releaseFlow(live.flowId)
        return
      }
      root._saveLiveRegion(outcome, live, () => {
        root._closeRegion(id)
        root._liveRegion = null
      })
      return
    }
    if (!root._regionIdentityValid(id, seed) || seed === null || request === null
      || !root._screenValid(seed.screen) || !root._screenValid(request.screen)) {
      if (seed !== null && root._regionRequest === id && root._regionSeed === seed) {
        root._closeRegion(id)
        root._discardRegionSeed()
        root._activeJob = 0
        root._releaseFlow(seed.flowId)
        if (!root._screenValid(seed.screen)) {
          root._daemonNotify("Screenshot", "Screen disconnected")
        }
      }
      return
    }
    // The seeded branch mints a NEW job for the crop that follows.
    root._closeRegion(id)
    root._jobSeq++
    const jobId = root._jobSeq
    root._activeJob = jobId
    root._ensureOutputDir(
      () => root._captureSeedRegion(x, y, w, h, seed, jobId), seed.config.saveToDisk,
      seed.flowId, jobId, seed.screen)
  }

  function _saveLiveRegion(outcome, live, closeSelector) {
    const x = Number(outcome.x) || 0
    const y = Number(outcome.y) || 0
    const w = Number(outcome.w) || 0
    const h = Number(outcome.h) || 0
    const result = outcome.grab
    const frameW = Number(outcome.grabFrameW) || 0
    const frameH = Number(outcome.grabFrameH) || 0
    if (result === null || result === undefined
      || typeof result.saveToFile !== "function" || frameW <= 0 || frameH <= 0) {
      // The live branch's preview never became a grab result. This is the
      // failure the user sees as "Region preview not ready": a missing
      // grab handle and a 0-sized frame are different bugs with one toast.
      closeSelector()
      root._activeJob = 0
      root._daemonNotify("Screenshot", "Region preview not ready")
      root._releaseFlow(live.flowId)
      return
    }
    const full = root.runtimeDir + "/live-region-" + root._nextStem() + ".png"
    root._ownPath(full)
    // The selector's own grab, saved by us. It is a full-screen frame
    // and the region is cut out of it afterwards, so the file written
    // here is always the whole screen and the crop below is what cuts
    // the selection out of it.
    const ok = result.saveToFile(full)
    const liveSeed = {
      id: live.jobId, jobId: live.jobId, path: full, url: Paths.toFileUrl(full),
      frameW: frameW, frameH: frameH, screen: live.screen,
      config: live.config, flowId: live.flowId
    }
    closeSelector()
    root._regionSeed = liveSeed
    if (!ok) {
      root._regionSeed = null
      root._removeJobPaths(full, "")
      root._activeJob = 0
      root._daemonNotify("Screenshot", "Region preview save failed")
      root._releaseFlow(live.flowId)
      return
    }
    root._ensureOutputDir(
      () => root._captureSeedRegion(x, y, w, h, liveSeed, live.jobId),
      live.config.saveToDisk, live.flowId, live.jobId, live.screen)
  }

  function _regionCancelled(id) {
    const seed = root._regionSeed
    if (root._liveRegion !== null) {
      const live = root._liveRegion
      if (!root._regionIdentityValid(id, null)) return
      // No file has been written at this point in the live branch: the
      // selector was cancelled before it handed back a grab result.
      root._closeRegion(id)
      root._liveRegion = null
      root._activeJob = 0
      root._releaseFlow(live.flowId)
      return
    }
    if (!root._regionIdentityValid(id, seed)) return
    // The seeded branch has a file on disk by this point, and discarding the
    // seed is what removes it.
    root._closeRegion(id)
    root._discardRegionSeed()
    root._releaseFlow(seed.flowId)
  }

  function _regionFailed(id, reason) {
    // A request with no record has no view: the controller that owned it
    // is gone, so nothing will settle it again and the flow is released
    // here instead of staying claimed for a surface that is not there.
    if (Services.Tools.regionSpec(id) === null) {
      root._closeRegion(id)
      root._liveRegion = null
      root._activeJob = 0
      root._discardRegionSeed()
      root._releaseFlow(root._activeFlow)
      return
    }
    const seed = root._regionSeed
    if (root._liveRegion !== null) {
      const live = root._liveRegion
      if (!root._regionIdentityValid(id, null)) return
      root._closeRegion(id)
      root._liveRegion = null
      root._activeJob = 0
      root._daemonNotify("Screenshot", reason)
      root._releaseFlow(live.flowId)
      return
    }
    if (!root._regionIdentityValid(id, seed)) return
    root._closeRegion(id)
    root._discardRegionSeed()
    root._daemonNotify("Screenshot", reason)
    root._releaseFlow(seed.flowId)
  }

  // Arm the persistent shot window for one capture: retarget, show (the
  // null -> target captureSource swap opens a fresh recording context, so
  // the attempt loop below always sees a new frame), run.
  //
  // The geometry goes on the arm line rather than on the grab line because
  // this is where the screen and both scale ratios are decided: the
  // compositor scale that maps a selection onto frame pixels, and the
  // window DPR that sizes the grab target. They are different numbers and
  // a capture cut to the wrong grid looks like a soft screenshot rather
  // than like a bug.
  function _armShot(targetScreen, mode, immediate, flags, windowSource = null) {
    root._jobSeq++
    root._activeJob = root._jobSeq
    shotWin.directWindow = windowSource !== null
    shotWin.windowSource = windowSource
    shotWin.targetScreen = targetScreen
    shotWin.mode = mode
    shotWin.jobId = root._activeJob
    shotWin.config = root._captureConfig(flags)
    root._shotScreen = targetScreen
    root._activeShot = shotWin
    root._beginFrame(shotWin, immediate)
  }

  // The whole-screen capture entry point. Every refusal here is a
  // transition a user can see - a key that did nothing.
  //
  // `keepSurfaces` is the mode that photographs the screen as it stands;
  // see _claimFlow. It is honoured only on a flow this call starts, so a
  // flow handed in from the picker handoff keeps the flag it was claimed
  // with rather than one passed to the wrong stage.
  function capture(mode, screen, existingFlow, immediate, keepSurfaces, flags) {
    if (!root._runtimeReady) {
      if (root._runtimeFailed || Number(existingFlow) > 0) return false
      return root._queueStart(() => root.capture(mode, screen, existingFlow, immediate, keepSurfaces, flags))
    }
    const supplied = Number(existingFlow) || 0
    if (supplied > 0 && root._activeFlow !== supplied) return false
    if (supplied === 0 && immediate !== true && root._debounced("capture")) return false
    const flowId = supplied > 0 ? supplied : root._claimFlow("capture", keepSurfaces)
    if (flowId === 0) return false
    const targetScreen = screen !== undefined && screen !== null
      ? screen : root._targetScreen()
    if (!root._screenValid(targetScreen)) {
      root._releaseFlow(flowId)
      return false
    }
    root._pendingAnnotate = null
    root._armShot(targetScreen, mode, immediate === true, flags)
    return true
  }

  // Start the compositor's screencopy. The immediate shape fires one
  // capture on the next tick and then polls; the ordinary one starts
  // polling straight away at a shorter interval. Both are bounded by the
  // attempt count below, so neither can spin. Delivery itself is
  // signal-driven (onHasContentChanged -> _settleFrame); the poll only
  // re-requests.
  function _beginFrame(win, immediate) {
    win.view.attempts = 0
    frameTimer.win = win
    if (immediate === true) {
      frameTimer.interval = root.framePollMs
      Qt.callLater(() => {
        if (frameTimer.win !== win || win.view === null) return
        win.view.captureFrame()
        frameTimer.restart()
      })
      return
    }
    frameTimer.interval = root.frameFirstPollMs
    frameTimer.restart()
  }

  // Settle one grabbed frame: deliver it when the job is still live,
  // fail it otherwise. Single home for the liveness check and the
  // timeout branch, called from the poll and from the content signal
  // alike so the two can never disagree on the verdict.
  function _settleFrame(win) {
    if (win === null) return false
    const jobId = Number(win.jobId) || 0
    const flowId = Number(root._activeFlow) || 0
    if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) return false
    win.view.attempts = 0
    if (win.view.hasContent) {
      root._deliver(win, jobId, flowId)
    } else {
      root._fail(win, "frame never arrived", flowId, jobId)
    }
    return true
  }

  // Frame poll bounds, named: first poll faster, then the retry cadence.
  readonly property int frameFirstPollMs: 120
  readonly property int framePollMs: 250
  Timer {
    id: frameTimer

    property var win: null
    interval: root.frameFirstPollMs
    repeat: true
    running: false
    onTriggered: {
      const win = frameTimer.win
      if (win === null) {
        frameTimer.stop()
        return
      }
      const jobId = Number(win.jobId) || 0
      const flowId = Number(root._activeFlow) || 0
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) {
        frameTimer.stop()
        return
      }
      if (win.view.hasContent || win.view.attempts >= 8) {
        frameTimer.stop()
        root._settleFrame(win)
        return
      }
      // The poll itself: up to eight re-requests per capture. The
      // interval settles to the retry cadence after the first poll.
      win.view.attempts++
      win.view.captureFrame()
      frameTimer.interval = root.framePollMs
    }
  }

  // Keeps the grab result alive across the async save.
  property var _grabResult: null

  property var _pendingFinish: null  // { win, mode, url }
  property int _decodeAttempts: 0

  function _deliver(win, expectedJobId, expectedFlowId) {
    root._decodeAttempts = 0
    root._grabView(win, expectedJobId, expectedFlowId)
  }

  // Grab watchdog bound, named: a grab whose callback never arrives
  // fails here instead of hanging the capture.
  readonly property int grabWatchdogMs: 2500
  Timer {
    id: grabWatchdog

    interval: root.grabWatchdogMs
    property var win: null
    property int jobId: 0
    property int flowId: 0
    onTriggered: {
      const win = grabWatchdog.win
      const jobId = grabWatchdog.jobId
      const flowId = grabWatchdog.flowId
      grabWatchdog.win = null
      grabWatchdog.jobId = 0
      grabWatchdog.flowId = 0
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) return
      // `grabToImage` accepted the call and its callback never arrived.
      // That is distinct from a grab that was refused outright, and it is
      // the one that hangs a capture if the watchdog is ever wrong.
      root._fail(win, "grab callback timed out", flowId, jobId)
    }
  }

  function _stopGrabWatchdog() {
    grabWatchdog.stop()
    grabWatchdog.win = null
    grabWatchdog.jobId = 0
    grabWatchdog.flowId = 0
  }

  // Qt multiplies targetSize by its effective DPR. Convert the physical
  // screencopy source size into that target space before grabbing.
  function _grabView(win, expectedJobId, expectedFlowId) {
    const requestedJobId = Number(expectedJobId) || 0
    const requestedFlowId = Number(expectedFlowId) || 0
    const jobId = requestedJobId > 0 ? requestedJobId : Number(win.jobId) || 0
    const flowId = requestedFlowId > 0 ? requestedFlowId : Number(root._activeFlow) || 0
    if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)
      || Number(win.jobId) !== jobId) return
    const mode = String(win.mode)
    const source = ShotLib.grabSourceSize(win.view.width, win.view.height, win.dpr,
      win.view.sourceSize.width, win.view.sourceSize.height)
    const target = ShotLib.grabTargetSize(source.width, source.height, win.view.reportedDpr)
    grabWatchdog.win = win
    grabWatchdog.jobId = jobId
    grabWatchdog.flowId = flowId
    grabWatchdog.restart()
    // The two sizes are the whole point of this function and they are not
    // the same number. `source` is the physical screencopy frame Qt will
    // read; `target` is what `grabToImage` is asked to render at, which Qt
    // multiplies by the window's own DPR before writing. Getting the second
    // one wrong saves a fraction of the frame, and the symptom is a soft
    // screenshot rather than an error.
    const grab = win.view.grabToImage(result => {
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)
        || Number(win.jobId) !== jobId) {
        if (grabWatchdog.jobId === jobId && grabWatchdog.flowId === flowId)
          root._stopGrabWatchdog()
        return
      }
      root._stopGrabWatchdog()
      const url = result !== null && result !== undefined && result.url !== undefined
        ? String(result.url) : ""
      if (url === "") {
        // Qt accepted the grab and produced a result with no url. "No result
        // at all" and "a result with no url" are different failures, and both
        // arrive here.
        root._fail(win, "grab failed", flowId, jobId)
        return
      }
      root._grabResult = result
      root._pendingFinish = {
        win: win, mode: mode, url: url, jobId: jobId, flowId: flowId
      }
      root._mark("decode")
      win.frameProbe.source = url
      decodeTimer.restart()
    }, Qt.size(target.width, target.height))
    if (!grab) {
      // Refused synchronously: nothing was scheduled and the watchdog is
      // the only thing still running, so it is stopped here rather than
      // left to fire a second, misleading failure.
      root._stopGrabWatchdog()
      root._fail(win, "grabToImage refused", flowId, jobId)
    }
  }

  // Fires when a grabbed URL never decodes. Re-grabs the live view (its
  // frame keeps flowing) up to two extra attempts, then fails loudly -
  // never stalls. Named bound like the grab watchdog above.
  readonly property int decodeWatchdogMs: 2500
  Timer {
    id: decodeTimer

    interval: root.decodeWatchdogMs
    onTriggered: {
      if (root._pendingFinish === null) return
      const pending = root._pendingFinish
      const jobId = Number(pending.jobId) || 0
      const flowId = Number(pending.flowId) || 0
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) {
        root._pendingFinish = null
        root._grabResult = null
        if (pending.win !== null && pending.win !== undefined) pending.win.frameProbe.source = ""
        return
      }
      const win = pending.win
      if (root._decodeAttempts >= 2) {
        root._fail(win, "frame decode stalled", flowId, jobId)
        return
      }
      // A retry re-grabs from scratch: three grabs for one capture is a
      // decode problem, not a busy compositor.
      root._decodeAttempts++
      root._pendingFinish = null
      root._grabResult = null
      win.frameProbe.source = ""
      root._grabView(win, jobId, flowId)
    }
  }

  // The file plan for one capture, before anything is written. `dir` is the
  // destination root, `cropDst` the region target that the tail consumes,
  // and `finalPath` the saved destination a deferred capture lands on after
  // annotation. Pure over the config and the mode, so the two planners do
  // not have to keep two copies of the pending/clipboard/saved branches in
  // step.
  function _planShotPaths(config, mode, pendingCrop, stem) {
    const suffix = ShotLib.suffixFor(config.fileType)
    const isSeed = mode === "region-seed"
    const defer = !isSeed && config.autoAnnotate
    const dir = defer ? root.runtimeDir
      : (config.saveToDisk && !isSeed ? Paths.screenshotsDir : root.runtimeDir)
    const isRegion = !isSeed && pendingCrop !== null
    const cropDst = isRegion
      ? (defer ? SU.joinPath(root.runtimeDir, "pending-" + stem + "." + suffix)
        : config.saveToDisk ? SU.joinPath(Paths.screenshotsDir, stem + "." + suffix)
        : SU.joinPath(root.runtimeDir, "clipboard-" + stem + "." + suffix))
      : ""
    const fullTemp = isRegion ? SU.joinPath(root.runtimeDir, "full-" + stem + "." + suffix) : ""
    const path = isSeed ? SU.joinPath(root.runtimeDir, "region-seed-" + stem + ".png")
      : isRegion ? fullTemp
      : defer ? SU.joinPath(dir, "pending-" + stem + "." + suffix)
      : config.saveToDisk ? SU.joinPath(dir, stem + "." + suffix)
      : SU.joinPath(dir, "clipboard-" + stem + "." + suffix)
    const finalPath = defer && config.saveToDisk
      ? SU.joinPath(Paths.screenshotsDir, stem + "." + suffix) : ""
    return {
      suffix: suffix, dir: dir, isSeed: isSeed, isRegion: isRegion,
      defer: defer, cropDst: cropDst, fullTemp: fullTemp,
      path: path, finalPath: finalPath
    }
  }

  function _finish(win, probeImage, expectedJobId, expectedFlowId) {
    const pending = root._pendingFinish
    const jobId = Number(expectedJobId) || 0
    const flowId = Number(expectedFlowId) || 0
    if (pending === null || pending.win !== win
      || !ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)
      || Number(pending.jobId) !== jobId || Number(pending.flowId) !== flowId
      || Number(win.jobId) !== jobId) return
    const mode = String(pending.mode)
    const screen = win.targetScreen
    const currentConfig = win.config !== null && win.config !== undefined ? win.config
      : root._captureConfig(null)
    const config = {
      fileType: String(currentConfig.fileType), saveToDisk: currentConfig.saveToDisk === true,
      autoAnnotate: currentConfig.autoAnnotate === true,
      showNotification: currentConfig.showNotification === true
    }
    const result = root._grabResult
    const fw = Math.round(probeImage.implicitWidth)
    const fh = Math.round(probeImage.implicitHeight)
    const pendingCrop = root._pendingCrop
    const previousPath = root.lastPath
    // The ratio this window's logical pixels map onto the frame that was
    // just decoded, measured from the two. win.dpr is the monitor's
    // configured compositor scale, which is not the same number once Qt's
    // own ratio is in the window's logical size - and this is the grid fw
    // and fh are counted in, so it is the only one that lines up with them.
    const dpr = fw > 0 && win.view.width > 0 ? fw / win.view.width
      : (win.dpr > 0 ? win.dpr : 1)
    root._pendingFinish = null
    root._pendingCrop = null
    if (!(fw > 0 && fh > 0) || result === null || result === undefined) {
      root._fail(win, "empty frame", flowId, jobId)
      return
    }
    const stem = root._nextStem()
    const plan = root._planShotPaths(config, mode, pendingCrop, stem)
    const defer = plan.defer
    const cropDst = plan.cropDst
    const fullTemp = plan.fullTemp
    const path = plan.path
    const finalPath = plan.finalPath
    // The save plan, before the write. The destination decides the rest of the
    // flow - a deferred temp is consumed by the editor, a clipboard file is
    // deleted after the URI is published, and a seed is deleted when the
    // region is chosen or dismissed. `dpr` above is the measured ratio the
    // crop rect is mapped through.
    root._ownPath(path)
    if (fullTemp !== "") root._ownPath(fullTemp)
    if (cropDst !== "") root._ownPath(cropDst)
    root._ensureOutputDir(() => {
      if (!ShotLib.jobLive(jobId, root._activeJob, flowId, root._activeFlow)) {
        root._removeJobPaths(path, cropDst)
        return
      }
      if (!root._screenValid(screen)) {
        root._fail(win, "screen disconnected", flowId, jobId)
        return
      }
      if (root._grabResult !== result) {
        // The grab was superseded between the decode and the write: the
        // file is not written and the result object is gone.
        root._fail(win, "grab expired", flowId, jobId)
        return
      }
      let crop = null
      if (pendingCrop !== null) {
        // The pending rect is window-logical; the crop is cut in frame
        // pixels, so the compositor scale is applied before the clamp.
        crop = RectMath.clampRect(RectMath.scaleRect(pendingCrop, dpr), fw, fh)
      }
      const ok = typeof result.saveToFile === "function" && result.saveToFile(path)
      if (!ok) {
        root._removeJobPaths(path, cropDst)
        root._fail(win, "save failed: " + path, flowId, jobId)
        return
      }
      // The transition: the frame is on disk. Everything after it (crop,
      // clipboard, editor) can still fail.
      root._finishTail({
        id: stem, jobId: jobId, win: win, mode: mode,
        path: path, crop: crop, cropTo: cropDst,
        defer: defer, finalPath: finalPath, frameW: fw, frameH: fh,
        prev: previousPath, screen: screen, config: config, flowId: flowId
      })
    }, config.saveToDisk, flowId, jobId, screen)
  }

  // The completion toast. The copy is fixed text from ShotLib and the
  // summary names the destination. When auto-annotate is off, both a saved
  // file and the clipboard-only runtime temp are something the user can still
  // act on, so both forms carry the two notification actions.
  function _notifyDone(delivery) {
    const saved = delivery.config.saveToDisk === true
    const summary = saved ? "Screenshot Saved" : "Screenshot Copied"
    const body = ShotLib.notifyBody(delivery.mode, saved)
    if (delivery.config.autoAnnotate !== true && delivery.path !== "") {
      root._notifyActions(summary, body, delivery.path)
      return
    }
    root._daemonNotify(summary, body, "Screenshots")
  }

  // `notify-send -A` implies --wait, so this child lives for the toast (or
  // until a button is clicked) and prints the chosen action name on stdout.
  // The process is the notification's only listener - no notification id or
  // D-Bus subscription is involved - and its stdout is read after it exits.
  //
  // The shot itself rides along under `x-vb-preview`, and the card draws it in
  // place of the body text: a capture is recognised by its frame, not by the
  // line saying where it went.
  //
  // No `-r`: every capture is its own notification, so a second toast stacks
  // under the first instead of rewriting the first one's picture, buttons and
  // deadline in place. The waiters are therefore kept per toast - the earlier
  // child still owns the earlier card, and clicking either one acts on the
  // shot that card shows.
  function _notifyActions(summary, body, path) {
    // `-t 0` and `x-vb-timeout` are one decision, and the reason is a pause. A
    // waiting notify-send bounds its own wait with `-t` and exits at that mark
    // ("Wait timeout expired") whatever the daemon does with the notification,
    // so a 3000ms client timer here would kill the only listener for these two
    // buttons while a hovered card is still on screen with them looking live.
    // With no timer the child waits for the close, and the hint names the
    // 3000ms deadline the daemon keeps instead - a deadline that pauses with
    // the pointer, which is the whole point of moving it there.
    const argv = ["notify-send", "-t", "0", "-a", "Screenshots",
      "-A", "annotate=Annotate", "-A", "open=Open",
      "-h", "string:x-vb-preview:" + path,
      "-h", "int:x-vb-timeout:" + root.toastTimeoutMs, summary, body]
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      root._discardToastTemp(path)
      root._daemonNotify(summary, body, "Screenshots")
      return
    }
    root._toastProcesses = root._toastProcesses.concat([proc])
    proc.exited.connect(() => {
      // Each child is its own toast's listener: take this one out of the live
      // set and answer for the shot it was started for, whatever the other
      // toasts are doing.
      root._toastProcesses = root._toastProcesses.filter(p => p !== proc)
      let action = ""
      try {
        action = proc.stdout ? String(proc.stdout.text || "").trim() : ""
      } catch (e) {}
      proc.destroy()
      if (action === "annotate") root.annotate(path)
      else if (action === "open") Exec.run(["xdg-open", path])
      else root._discardToastTemp(path)
    })
    proc.running = true
  }

  // The clipboard-only temp is this flow's, not the user's. A toast that
  // expires without an action leaves nothing to keep; a saved path is left
  // alone because it is under Pictures, not the runtime directory.
  function _discardToastTemp(path) {
    if (!SU.isUnder(String(path), root.runtimeDir)) return
    root._forgetPath(path)
    Exec.rm(path)
  }

  // In-flight copy children, tracked so a cancelled flow can kill them.
  function _trackCopyProcess(proc) {
    root._copyProcesses = root._copyProcesses.concat([proc])
  }

  function _untrackCopyProcess(proc) {
    root._copyProcesses = root._copyProcesses.filter(p => p !== proc)
  }

  // The paste itself: `sh -c 'wl-copy --type <mime> < file'`. wl-copy
  // buffers stdin before it claims the selection, so a zero exit means the
  // bytes are its own and a one-shot source can be removed here.
  function _copyImage(path, deleteAfter, owner, done, failed) {
    if (owner !== null && root._activeDelivery !== owner) return
    if (!SU.isUnder(String(path), root.runtimeDir)) root._forgetPath(path)
    const argv = Exec.setsidTimeoutCmd(ShotLib.copyImageCmd(path), 10)
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      if (typeof failed === "function") failed()
      return
    }
    root._trackCopyProcess(proc)
    proc.exited.connect((code) => {
      proc.destroy()
      root._untrackCopyProcess(proc)
      if (owner !== null && root._activeDelivery !== owner) return
      if (code === 0) {
        if (deleteAfter === true) {
          Exec.rm(path)
          root._forgetPath(path)
        }
        if (typeof done === "function") done()
        return
      }
      if (typeof failed === "function") failed()
    })
    proc.running = true
  }

  // Fire-and-forget for the paths with nothing to click (auto-annotate and
  // failures). No `-r` here either: one call, one notification.
  function _daemonNotify(summary, body, appName = "Vibranium") {
    Exec.run(["notify-send", "-t", String(root.toastTimeoutMs),
      "-a", appName, summary, body])
  }

  // The single loud-failure path. Every stage that cannot recover funnels
  // here: the reason is the fixed string the failing stage chose, and it is
  // the reason the toast carries too, so the two cannot disagree about what
  // happened.
  function _fail(win, reason, flowId, jobId) {
    const requestedFlow = Number(flowId) || 0
    const expectedJob = Number(jobId) || 0
    if (requestedFlow > 0 && requestedFlow !== root._activeFlow) return
    if (expectedJob > 0 && expectedJob !== root._activeJob) return
    root._stopFlowTimers()
    root._pendingCrop = null
    if (root._pendingAnnotate !== null) {
      const pending = root._pendingAnnotate
      root._pendingAnnotate = null
      Exec.rm(pending.temp)
      root._forgetPath(pending.temp)
      root.lastPath = pending.prev
    }
    root._activeDelivery = null
    root._activeJob = 0
    root._releaseShot()
    root._grabResult = null
    root._discardRegionSeed()
    root._removeOwnedPaths()
    root._daemonNotify("Screenshot", "Capture failed: " + reason)
    root._releaseFlow(requestedFlow > 0 ? requestedFlow : root._activeFlow)
  }

  function _notifyError(label) {
    root._daemonNotify("Screenshot", label + " not found")
  }

  // ~/Pictures/Screenshots may not exist on first run (bash ran mkdir -p).
  // Quickshell has no directory primitive; probe with FileView and create
  // via mkdir -p exactly once per session when needed.
  property bool _dirChecked: false

  // The first capture of a session pays for a directory probe and
  // possibly a `mkdir`. Both are one-shot and cached in `_dirChecked`, so
  // every later capture avoids that cost.
  function _ensureOutputDir(cb, saveToDisk, expectedFlow, expectedJob, expectedScreen) {
    const needed = saveToDisk === undefined ? root.saveToDisk : saveToDisk
    const requestedFlow = Number(expectedFlow) || 0
    const requestedJob = Number(expectedJob) || 0
    const flowId = requestedFlow > 0 ? requestedFlow : Number(root._activeFlow) || 0
    const jobId = requestedJob > 0 ? requestedJob : Number(root._activeJob) || 0
    const screen = expectedScreen !== undefined ? expectedScreen : null
    if (!needed) {
      cb()
      return
    }
    if (root._dirChecked) {
      cb()
      return
    }
    dirProbe.path = Paths.screenshotsDir
    dirProbe.waitForJob()
    if (dirProbe.loaded) {
      root._dirChecked = true
      cb()
      return
    }
    root._mkdirOutputDir(cb, flowId, jobId, screen)
  }

  function _mkdirOutputDir(cb, flowId, jobId, screen) {
    const argv = Exec.setsidTimeoutCmd(["mkdir", "-p",
      Paths.screenshotsDir], 15)
    const proc = jobComp.createObject(root, { command: argv })
    if (proc === null) {
      root._fail(root._activeShot, "cannot create " + Paths.screenshotsDir, flowId, jobId)
      return
    }
    root._mkdirProcess = proc
    proc.exited.connect((code) => {
      const timedOut = code === 124
      proc.destroy()
      if (root._mkdirProcess === proc) root._mkdirProcess = null
      if (flowId !== root._activeFlow || jobId !== root._activeJob) return
      if (code === 0 && root._screenValid(screen)) {
        root._dirChecked = true
        cb()
      } else if (code !== 0) {
        root._fail(root._activeShot, timedOut
          ? "screenshot directory creation timed out"
          : "cannot create " + Paths.screenshotsDir, flowId, jobId)
      } else {
        // mkdir succeeded and the screen went away in the same tick. The
        // directory is now cached, so the next capture on any screen will
        // not pay for it again - which is the only thing this branch is
        // actually for.
        root._dirChecked = true
        root._fail(root._activeShot, "screen disconnected", flowId, jobId)
      }
    })
    proc.running = true
  }

  FileView {
    id: sourceProbe

    path: ""
    printErrors: false
  }

  FileView {
    id: dirProbe

    path: ""
    printErrors: false
  }

  // One process template for every one-shot job this service runs. The exit
  // code is the answer, so each createObject call gets its own Process and
  // there is no reason to declare the same wrapper six times.
  Component {
    id: jobComp

    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }

  IpcHandler {
    id: ipc
    target: "screenshots"

    function help(command: string): string {
      return UnitIpc.help("screenshots", "Screenshots", "Manage screenshots & annotations", [
        { name: "capture", usage: " [plain] [copy] [save] screen|region|window [current]", help: "capture the active screen, a picked region, or a window; current skips the selector" },
        { name: "picker", help: "choose region, screen or window" },
        { name: "annotate", help: "(path) open the annotation editor" },
        { name: "last", help: "pathname of the last capture" },
      ], command)
    }
    function ping(): string { return "pong" }
    function status(): string {
      return JSON.stringify({
        unit: "screenshots",
        busy: root._flow !== "" || root._queuedStart !== null,
        fileType: root.fileType,
        lastPath: root.lastPath
      })
    }
    // The verbs report the verdict of the call, not the request: `ok` here
    // means a flow was opened and the pipeline is running.
    // `screen`, `region` and `window current` grab the frame that is on
    // screen right now; `window` opens the native selector. The direct paths
    // ask for no picker: an overlay asking "region, screen or window?"
    // between the keypress and the frame is the delay they are meant to skip.
    // They pass keepSurfaces so an open menu is in the picture, which is the
    // point when documenting a menu or an error.
    function capture(target: string, flags: string, sub: string): string {
      const set = { plain: false, copy: false, save: false }
      const list = String(flags || "").split(/\s+/).filter(v => v !== "")
      for (let i = 0; i < list.length; i++) {
        if (Object.prototype.hasOwnProperty.call(set, list[i])) set[list[i]] = true
      }
      if (sub !== undefined && sub !== null && sub !== "" && target !== "window") {
        return "error: 'current' is only valid with window"
      }
      let ok = false
      if (target === "screen") ok = root.capture("screen", undefined, 0, true, true, set)
      else if (target === "region") ok = root.openRegionSelect(undefined, 0, true, true, set)
      else if (target === "window") {
        const result = sub === "current"
          ? root.captureFocusedWindow(set)
          : root.openWindowSelect(undefined)
        if (result === "no-window") {
          return sub === "current"
            ? "unavailable: no focused window" : "unavailable: no selectable window"
        }
        ok = result === true
      } else return "error: unknown capture target"
      return ok ? "ok" : "error: capture refused"
    }
    function picker(): string {
      const ok = root.openPicker()
      return ok ? "ok" : "error: picker unavailable"
    }
    function annotate(path: string): string {
      const ok = root.annotate(path)
      return ok ? "ok" : "error: nothing to annotate"
    }
    function last(): string { return root.lastPath }
  }
}
