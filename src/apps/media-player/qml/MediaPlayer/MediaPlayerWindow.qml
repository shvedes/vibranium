pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import QtQuick.Layouts
import QtQuick.Effects
import Qt.labs.folderlistmodel
import Vibranium.Common.Context 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Host 1.0
import "MediaPlayerMeta.js" as Meta
import "lib/AnnotationCatalog.js" as AnnotationCatalog
import "lib/AnnotationPaint.js" as AnnotationPaint
import "lib/PhotoAdjust.js" as PhotoAdjust
import "lib/ShotLib.js" as ShotLib
import "../Vibranium/Common/Core/text/StringUtils.js" as SU
import "../Vibranium/Common/Core/text/Format.js" as Format
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache

// The media player window: one image, its neighbours in the folder, a
// full-width toolbar that can auto-hide, and a status bar over the bottom of
// the picture. A pinned bar owns its layout band; an auto-hiding or fullscreen
// bar slides over the picture instead, so showing it never re-fits the image.
//
// A plain QtQuick `Window`, not a `PanelWindow`. The source is an
// `ApplicationWindow` and needs what only a toplevel has: a `title`, a
// `minimumWidth`, a `visibility` to toggle fullscreen through, and a
// `transientParent` for the picker over it. Quickshell 0.3.1's `PanelWindow`
// declares none of those - `anchors`, `margins`, `relativeX`/`relativeY` and
// `screen` are the whole of its placement block, and a layer-shell surface has
// no `title`, no size floor and no `visible` at all. Every other overlay this
// shell draws is a layer surface and none of them is a window; this one has to
// be, because a picture viewer that the compositor does not list is a picture
// viewer nobody can raise, move or switch to.
//
// The chrome is an ambient gradient on the window ground, two translucent
// bars sampled out of the picture behind them, and the viewer's own flat
// buttons. Every color and font family is a shell token rather than a private
// theme object, so the window follows a palette change without this file
// being read again.
//
// The root object is a holder, not the window, and that is not decoration. Qt
// builds a `Window` created inside a QQuickItem as a rendered surface inside
// that item rather than as a native platform window, so it never reaches the
// compositor's window list. `MediaPlayerController.qml` builds this file
// through a `Loader`, and a `Loader` is a QQuickItem (`QQuickLoader` derives
// from `QQuickImplicitSizeItem` in QtQuick's own type description), so a
// `Window` root loaded that way has no non-Item between it and the loader.
// Declaring the window as a property of a plain object is the whole job the
// root does.
//
// The holder is also where the state lives, which is for the linter rather than
// for taste: qmllint's unqualified-access rule flags every read of a member of
// an enclosing element that is not the component root, so state carried by the
// window and read back as `win.x` is one warning per read and none of them are
// about the code. Reading it as `root.x` - the root, which the rule exempts -
// is the same structure with none of the noise, so nothing here is silenced
// with a lint pragma.

QtObject {
  id: root

  // ---------------------------------------------------------------- surface

  // The window, for whoever needs to move, close or re-request it. The
  // controller builds this file and drives `openPath`, so it needs the window
  // itself rather than a second opinion about whether it is up.
  readonly property Window window: root.win

  // The controller hands over an intent queued while the window was absent.
  property var controller: null
  property bool _initialRequestHandled: false

  // The native backend (owned by the controller) and the export job
  // owner. The exporter holds the busy state; the window only settles
  // prompts and notifications from its finished edge.
  readonly property var backend: root.controller !== null ? root.controller.backend : null
  readonly property bool exportBusy: root.exporter.exportBusy
  readonly property bool copyBusy: root.exporter.copyBusy
  property MediaPlayerExporter exporter: MediaPlayerExporter {
    backend: root.backend
    sourcePath: root.currentPath
    exportSize: root._exportSize()
    docWidth: root.docW()
    docHeight: root.docH()
    srcWidth: root.sourceW()
    srcHeight: root.sourceH()
    cropX: root.cropOffsetX
    cropY: root.cropOffsetY
    rotation: root.rotationNormalized
    grade: root.editAdjust
    blurPlatePath: root._blurPlatePath
    runtimeDir: root.runtimeDir
    annotations: annotations
    onFinished: (ok, target, isCopy, errorCode) => root._exportFinished(ok, target, isCopy, errorCode)
    onNeedsBlurPlate: root._ensureBlurPlate()
    onCopyFinished: (ok, path) => root._copyFinished(ok, path)
  }

  // Unsaved-edit state reported to the backend so an update-triggered
  // shell restart cannot silently discard it (the backend answers the
  // updater's busy probe from this flag plus its active jobs).
  readonly property bool dirtyState: root.hasEdits() || root.cropActive
  onDirtyStateChanged: root.backend?.setDirty(root.dirtyState)

  // Application-runtime session checkpoint. Playback and edits live in this
  // window's objects, which the runtime keeps across shell restarts and
  // updates; a replacement runtime can only reopen the file and resume the
  // playhead. Crop, rotation, grade and markup are not checkpointed, and the
  // record says when such edits existed instead of implying they survive.
  readonly property var sessionKey: [root.currentPath, root.dirtyState,
                                     videoPlayback.item?.transportPlaying === true,
                                     videoPlayback.item?.positionBucket ?? 0]

  function sessionSnapshot() {
    const media = videoPlayback.item
    return {
      version: 1,
      path: root.currentPath,
      position: media !== null && typeof media.currentPosition === "function"
        ? media.currentPosition() : 0,
      playing: media?.transportPlaying === true,
      unsavedEdits: root.dirtyState
    }
  }

  function probePreviewWarm(ms) {
    const media = videoPlayback.item
    if (media === null || media === undefined
        || typeof media.probePreviewWarm !== "function")
      return false
    return media.probePreviewWarm(ms)
  }

  function probePreviewHover(ms) {
    const media = videoPlayback.item
    if (media === null || media === undefined
        || typeof media.probePreviewHover !== "function")
      return false
    return media.probePreviewHover(ms)
  }

  function probePreviewScrub(ms) {
    const media = videoPlayback.item
    if (media === null || media === undefined
        || typeof media.probePreviewScrub !== "function")
      return false
    return media.probePreviewScrub(ms)
  }

  function probePreviewLeave() {
    const media = videoPlayback.item
    if (media === null || media === undefined
        || typeof media.probePreviewLeave !== "function")
      return false
    return media.probePreviewLeave()
  }

  function probePlay() {
    const media = videoPlayback.item
    if (media === null || media === undefined
        || typeof media.probePlay !== "function")
      return false
    return media.probePlay()
  }

  function _applyPendingPlayback() {
    const state = root.controller?.pendingPlayback ?? null
    // Keyed by path: it waits through the open transition (path, file type
    // and player facts land on separate edges) and never applies elsewhere.
    if (state === null || String(state.path ?? "") !== root.currentPath) return
    const media = videoPlayback.item
    const position = Number(state.position) || 0
    // `ready` can land before the duration does; a seek before `canSeek`
    // is dropped, so a resumed playhead waits for that edge as well.
    if (media === null || !media.ready || (position > 0 && !media.canSeek)) return
    root.controller.pendingPlayback = null
    if (position > 0) media.seekTo(position)
    if (state.playing === true && !media.transportPlaying) media.togglePlayback()
  }

  property Connections _playbackRestoreLink: Connections {
    target: videoPlayback.item
    ignoreUnknownSignals: true
    function onReadyChanged() { root._applyPendingPlayback() }
    function onCanSeekChanged() { root._applyPendingPlayback() }
  }

  // Saved-file thumbnail revisions (the holder-scoped copy of the
  // shell facade's cache): the pixmap cache outlives the window, so
  // a save bumps the revision and a stale preview cannot win.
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

  // Whether the controller currently presents this holder. A holder
  // built without a controller (probes) maps on its own.
  readonly property bool _appVisible: root.controller === null
    || (vbPresentation !== null && vbPresentation !== undefined
        && vbPresentation.state === "visible" && root.controller.window === root
        && root.controller._quitAfterLoad !== true)

  // The Qt screen carrying a host screen's name, or null. `Window.screen`
  // is a QQuickScreenInfo and `Ui.primaryScreen` is a host one, so the
  // two cannot be assigned across; the pair is matched on the output
  // name, and null leaves the compositor's own choice in place.
  function _screenFor(info) {
    if (info === null || info === undefined) return null
    // qmllint disable missing-property
    const list = Qt.application.screens
    // qmllint enable missing-property
    if (list === null || list === undefined) return null
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].name) === String(info.name)) return list[i]
    }
    return null
  }

  Component.onDestruction: {
    root._destroying = true
    // A session torn down outside the close verb still owes the capture flow
    // an answer, or its temp and exclusive claim would outlive the window.
    if (root.annotateSession) root._finishAnnotation("")
    root._flushEditPrefs()
    root._abortPicker()
    if (root._blurPlatePath) Exec.rm(root._blurPlatePath)
    if (root._pasteSource) Exec.rm(root._pasteSource)
    if (root._pasteTemp) Exec.rm(root._pasteTemp)
  }

  Component.onCompleted: {
    root._syncPreviewPaths(root.recentModel, root.recentFiles)
    root._syncPreviewPaths(root.recentFolderModel, root.recentFolders)
    root._noteEditPanelUse()
    const presentationGen = vbPresentation.generation
    Qt.callLater(() => {
      if (vbPresentation !== null && vbPresentation !== undefined
          && vbPresentation.state === "loading")
        vbPresentation.ready(presentationGen)
    })
    root.acceptPendingRequest()
    root._initialRequestHandled = true
  }

  function acceptPendingRequest() {
    const request = root.controller?.takeRequest()
    if (request?.flowId > 0) {
      if (!root.beginAnnotation(request.path, request.savePath, request.flowId))
        vbMediaPlayer.annotationDone(request.flowId, "")
    } else if (request?.path) {
      root.openPath(request.path)
    }
  }

  // Open a file the viewer can show. `url` is either a url (`file:///...`) or a
  // bare absolute filesystem path; the path form is prefixed here rather than at
  // each caller, because `Image.source` does not resolve a scheme-less string
  // into a loadable resource on its own.
  //
  // Returns whether there is anything to open, so a caller handed an empty
  // argument says so instead of showing an empty viewer and reporting success.
  // Whether the bytes decode is a separate question: the viewport draws its own
  // load-error line for that.
  function openPath(url) {
    const path = String(url ?? "")
    if (path.trim() === "") return false
    // A save owns the current document. Refuse before touching the folder
    // session: a failed open must not end the browse that is still up.
    if (root.exportBusy || root._destroying) return false
    // A directory opens as a folder session (File Manager "Open with",
    // folder drops, CLI paths): stat first so a folder is never fed to
    // the image decoder as if it were a file.
    const localPath = root.pathOf(path)
    if (localPath.startsWith("/") && root.backend !== null
        && root.backend !== undefined) {
      root.backend.statPath(localPath, function(result) {
        if (root._destroying || root.exportBusy) return
        if (result?.isDir === true) {
          root.openFolder(localPath)
        } else {
          root._folderSession = false
          root.openFile(path)
        }
      }, function() {
        root._folderSession = false
        root.openFile(path)
      })
      return true
    }
    // Opening a file by path is a one-file session, not a folder browse:
    // its neighbours belong to the strip only while the folder is open.
    root._folderSession = false
    return root.openFile(path)
  }

  // The loaded file's filesystem path, "" when nothing is loaded. Derived from
  // the loaded url rather than read off the picker, because a file also arrives
  // through a drop and through `openPath`, and the picker knows about neither.
  readonly property string currentPath: root.pathOf(root.currentFile)

  // ------------------------------------------------------------------ state

  // MotionPolicy is the single global animation switch; this is this file's
  // one reading of it. Every Behavior owned below carries `enabled:
  // root.animOn`, so turning hypr.animations.enabled off lands each value in
  // one frame instead of letting the local tweens keep running.
  readonly property bool animOn: MotionPolicy.enabled

  // The edit session's preferences survive the demand-loaded window and the
  // shell. The controller destroys this window after the close settle, so the
  // tool and the pen width live in the shell's JSON state under one section
  // instead of in a property that dies with the window. ShellState is the
  // reactive, atomic, disk-backed facade; no file work happens here.
  readonly property var editPrefs: ShellState.section("mediaPlayer") || ({})

  // Window geometry as seeds and floors on the holder, never as the window's
  // own `width` / `height`. The source read `root.width` for the status bar's
  // width cap, and in an ApplicationWindow that name is the window's own live
  // property - so a plain `property int width` on the holder would freeze that
  // cap at the seed size and stop it following a resize. The window is sized
  // from `baseW`/`baseH` and every live size is read back off `root.win`.
  property int baseW: 1180
  property int baseH: 760
  // Geometry floors, not seeds. A fixed 240px window clipped the welcome and
  // the edit footer, and a fixed 560px width let both docks squeeze the picture
  // to nothing. The floor is the largest of the layouts that can be on screen:
  // the welcome's four-card shelf, the live toolbar, and the picture with the
  // pinned info rail or edit dock. The strip and the bars add their own bands
  // to the height.
  // The transport row has a floor of its own. At the photo floor the
  // pinned info rail leaves only 340px of viewport, which is narrower than
  // the seek row and the trim footer; the window let that state open and
  // clipped the right-hand controls. Media keeps a 560px viewport even when
  // the rail is pinned (the rail still adds its own width on top).
  readonly property int welcomeCardW: 160
  readonly property int welcomeCardGap: 10
  readonly property int welcomeGutter: 48
  readonly property int welcomeMaxW: 680
  // Four cards at their full width plus the page gutters. Letting the grid
  // shrink below this is what put the fourth column under the window edge.
  readonly property int welcomeMinW: 4 * root.welcomeCardW
    + 3 * root.welcomeCardGap + root.welcomeGutter
  // Two full shelves plus the heading, actions and section gaps. The welcome
  // is a Flickable for a smaller display, but the normal floor should not make
  // the folder shelf start below the window.
  readonly property int welcomeMinH: 680
  readonly property int minViewW: root.isMedia ? 560 : 340
  readonly property int minViewH: 300
  // The toolbar is the widest fixed chrome in the window. Its implicit width
  // excludes the fill spacer, so adding the two 12px gutters gives the true
  // floor without hard-coding the icon count.
  readonly property int toolbarMinW: Math.ceil(toolbarRow.implicitWidth + 24)
  readonly property int minW: Math.max(root.welcomeMinW, root.toolbarMinW,
    root.minViewW
    + (root.infoPinned ? root.infoDockFullWidth : 0)
    + (root.editMode && root.hasFile ? root.editDockFullWidth : 0)
    // The video adjustment dock is a second side column, not an overlay: it
    // subtracts its width from the frame, so the window floor has to reserve
    // it or the transport row is clipped at the minimum width.
    + (root.isMedia && videoPlayback.item?.canAdjust === true
        && videoPlayback.item?.adjustmentsOpen === true
      ? videoPlayback.item.adjustmentDockWidth : 0))
  readonly property int minH: Math.max(root.welcomeMinH,
    root.minViewH
    + (root.chromeReserved ? root.topBarH : 0)
    + (root.chromeReserved && root.hasFile && !root.isMedia ? root.statusBarH : 0)
    + (root.chromeReserved && root.stripOpen && root.stripAvailable
      ? root.stripH : 0))

  // The open image and where it sits in its folder.
  property url currentFile
  readonly property string currentFileName: SU.basename(root.currentPath)
  property int currentIndex: -1

  // Whether an image is loaded. Stated once because three call sites want the
  // same fact - the empty state, the load-error line and the status bar's dot -
  // and `currentFile` is a url, whose empty spelling is only reachable through
  // its string form.
  readonly property bool hasFile: String(root.currentFile) !== ""
  readonly property bool isMedia: Meta.isMedia(root.currentFileName)
  readonly property bool mediaReady: root.isMedia ? videoPlayback.item?.ready === true : root.imageReady
  readonly property bool videoMarkupTextActive: videoPlayback.item?.markupEditingText === true
  readonly property bool mediaShortcuts: root.isMedia && root.dialogMode === "" && !root._homeTransition
    && !root.videoMarkupTextActive
  // The rotation chord is offered only where the matching toolbar control is
  // live: image editing/cropping owns orientation, and trim owns video turns.
  readonly property bool rotationShortcutAvailable: root.hasFile
    && root.dialogMode === "" && !root._homeTransition && !root.annotateSession
    && (root.isMedia
      ? videoPlayback.item?.hasVideo === true && videoPlayback.item?.trimOpen !== true
      : root.imageLoaded && !root.editMode && !root.cropActive && !root.exportBusy)
    && !annotations.textActive && !root.videoMarkupTextActive
    && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
  readonly property bool editHistoryShortcuts: root.isMedia
    ? root.mediaShortcuts && videoPlayback.item?.hasVideo === true
    : root.editMode && !root.cropActive && !root.exportBusy && !annotations.textActive
      && root.dialogMode === "" && !(editPanel.pickerOpen && editPanel.codeFocused)
  // A path is not a picture. The toolbar stays quiet until the decoder has
  // actually published a frame, so zoom, rotate and the session toggles cannot
  // be pressed during a pending or failed decode. Vectors have no
  // Image.Ready edge until their raster lands, so painted pixels are the
  // parallel answer there.
  readonly property bool imageLoaded: root.hasFile && !root.isMedia
    && (root.isVector ? img.paintedWidth > 0 : img.status === Image.Ready)

  // Page position: 0 is the viewer, 1 is the welcome. The image stage and the
  // welcome both follow this one value, so Home is a single coordinated fade
  // instead of a cut to an empty canvas. The file stays loaded until the
  // transition lands, so the picture that fades away is the one the user was
  // looking at.
  property real homeShift: 0
  property bool _homeTransition: false
  property NumberAnimation homeFade: NumberAnimation {
    target: root
    property: "homeShift"
    to: 1
    duration: Ui.normalMs
    easing.type: Easing.OutCubic
    onFinished: root._finishHome()
  }
  onAnimOnChanged: {
    if (!root.animOn && root._homeTransition) root._finishHome()
  }
  // The pages only follow the animated value while a Home fade is running.
  // Outside it their opacity is a fact of the file state: a loaded picture is
  // the viewer page, no picture is the welcome page. This is what keeps a
  // stalled or skipped animation from leaving the welcome over the image.
  readonly property real pageShift: root._homeTransition
    ? root.homeShift : (root.hasFile ? 0 : 1)

  // Whether the open file is a vector (SVG/SVGZ). A vector's natural size is
  // whatever its width/height attributes (or viewBox) spell - often 64px -
  // and drawing that tiny raster through the fit/zoom scale is what showed
  // SVGs pixelated: the GPU upscaled a postage stamp. The viewport below
  // re-rasterizes vectors at display size instead, and this flag is what
  // steers that path. Matched on the file name, which `openFile` already
  // percent-decoded, case-insensitively.
  readonly property bool isVector: /\.svgz?$/i.test(root.currentFileName)

  // Only GIF, which is animated by definition, goes through AnimatedImage.
  // Its loader holds the GUI thread for a full-size raster even with
  // `asynchronous: true` (measured: 511ms on an 8000x8000 JPEG, against 33ms
  // for a plain Image), so routing ordinary photos through it froze every
  // other shell surface while the viewer decoded a file. WebP is commonly a
  // still image, so it takes the responsive decoder and shows its first
  // frame; GIF keeps its animation.
  readonly property bool isAnimated: /\.gif$/i.test(root.currentFileName)

  // The palette key of the open file's format family (see MediaPlayerMeta.js),
  // "" for a format the table does not name. The info rail's Format dot used
  // to be forced to the accent for every media file; it now names the actual
  // container, and the legend lists the video and audio families with it.
  readonly property string fileTypeKey: Meta.typeKey(root.currentFileName)
  readonly property string fileIcon: Meta.iconFor(root.currentFileName)

  readonly property string fileSizeText: Format.formatBinaryFileSize(root.currentIndex >= 0
    ? root.folderModel.get(root.currentIndex, "fileSize") : 0)
  readonly property string filePositionText: root.annotateSession ? ""
    : Meta.position(root.currentIndex, root.folderModel.count)
  // One source-size answer for both the fit and the status bar. Image's
  // `sourceSize` is the requested decode size, not the landed one: for a
  // raster decoded at natural size it stays 0, so reading it here blanked the
  // resolution exactly where `img.sourceW/H` already had the fallback rule.
  // The extent is only true once a decoder has said so; `sourceW/H` themselves
  // fall back to 1 so the fit stays finite, which must not print as "1x1".
  readonly property bool _sourceSized: root.isVector
    ? vectorProbe.implicitWidth > 0 && vectorProbe.implicitHeight > 0
    : img.status === Image.Ready
  readonly property string dimensionsText: root.isMedia
    ? Meta.dimensions(videoPlayback.item?.frameSize.width, videoPlayback.item?.frameSize.height)
    : root._sourceSized ? Meta.dimensions(img.sourceW, img.sourceH) : ""

  // View transform. `fitToWindow` is the mode and `zoomFactor` is what it
  // overrides: dragging an image breaks the fit at the current scale, so a pan
  // is only ever applied to a broken fit.
  property real zoomFactor: 1.0
  property bool fitToWindow: true
  // Interactive steps stay modest: the fit can already put a very large photo
  // at a small scale, and a 1.25 step made a handful of wheel clicks feel like
  // a free fall. The absolute ceiling is deliberately low as well; the old
  // 1600% limit spent most of its range on pixels the source never had.
  readonly property real zoomStep: 1.2
  readonly property real zoomMaximum: 4.0
  readonly property real zoomMinimum: 0.1
  // The scale the view is drawing at. It is the fit while the fit owns the
  // frame and the explicit zoom once the user breaks it; putting the Behavior
  // here, rather than on `zoomFactor`, smooths the fit -> zoom handoff and the
  // reset back to fit as one motion. The image and the annotation surface read
  // this same value, so they cannot animate apart.
  property real viewScale: root.fitToWindow ? img.fitScale : root.zoomFactor
  // A session edge (opening a file, entering or leaving Edit) refits in one
  // frame. The tween stays for interaction-driven zoom, where the motion has
  // a start and an end the eye can follow.
  property bool _snapViewScale: false
  // A file switch holds the fit snap through the new decode. The new
  // `fitScale` arrives after the Image reports Ready, which is later than the
  // resetView tick; clearing the snap there would let the incoming picture
  // tween from the old fit to the new one as it appears.
  property bool _switchingFile: false
  // The outgoing slide owns its original display geometry until the shared
  // photo reveal has landed. Resizing the incoming image cannot refit it.
  property var _slideFrom: null
  property real photoReveal: 0
  readonly property real photoOpacity: root._slideFrom !== null
    ? (root._switchingFile || !img.hasPixels ? 0 : 1) : root.photoReveal
  property NumberAnimation photoFade: NumberAnimation {
    target: root
    property: "photoReveal"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.normalMs)
    easing.type: Easing.OutCubic
    onFinished: root._slideFrom = null
  }
  property int _switchSeq: 0
  property Timer fileSnapFallback: Timer {
    // Long enough to cover a large photo decode without leaving the snap (and
    // the loading state) stuck forever if the source never reports a status.
    interval: 10000
    repeat: false
    onTriggered: {
      // Release the scale snap after a long decode. The same source checks
      // still decide whether the photo and its backdrop can be revealed.
      root._snapViewScale = false
      root._settleSwitch(root._switchSeq)
    }
  }
  Behavior on viewScale {
    // The fit is geometry, not a gesture: while the docks or a turn are still
    // travelling, the picture has to fit the frame it is in on every frame.
    // Smoothing those updates as well would make the scale arrive after the
    // move that caused it, which reads as a second, delayed animation.
    enabled: root.animOn && !root._snapViewScale
      && (!root._fitDriven || root._cropZoomTransition)
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  // Whether the view has left its opening state. Compare the live transform
  // with the fit rather than with the mode flag: zooming in and back out lands
  // exactly on the opening scale, and the reset control should go quiet again.
  readonly property bool viewModified: root.hasFile
    && (root.rotationNormalized !== 0
      || Math.abs(root.panX) > 0.5 || Math.abs(root.panY) > 0.5
      || (!root.fitToWindow && Math.abs(root.zoomFactor - img.fitScale) > 0.0005))
  // The target is cumulative and never wrapped: 270 -> 360 reads as a +90
  // turn, not a -270 spin. The visible angle is the Behavior-smoothed copy.
  property int rotationAngle: 0
  readonly property int rotationNormalized: ((root.rotationAngle % 360) + 360) % 360
  property real rotationAnim: root.rotationAngle
  property bool _rotationSnap: false
  Behavior on rotationAnim {
    enabled: root.animOn && !root._rotationSnap
    NumberAnimation { duration: MotionPolicy.scaled(500); easing.type: Easing.OutExpo }
  }
  property real panX: 0
  property real panY: 0
  // Cursor-anchored zoom. There is no second pan tween: while a wheel step is
  // in flight the pan is DERIVED from the animated scale (`img.panLiveX/Y`),
  // so the point under the pointer is the zoom's fixed point on every frame
  // instead of the scale finishing first and the pan then catching up. When
  // the scale lands, or the hand takes over, the live pan is committed to
  // panX/panY and the ordinary centre-based model resumes.
  property bool _zoomAnchored: false
  property real _zoomAnchorX: 0
  property real _zoomAnchorY: 0
  // The anchored point in the image's own unrotated, unscaled coordinates,
  // measured from the picture's centre.
  property real _zoomLocalX: 0
  property real _zoomLocalY: 0

  // The scale has landed: fold the live pan into the committed one, and put
  // the fit mode back when the gesture ended exactly on the opening view.
  onViewScaleChanged: {
    if (!root._zoomAnchored) return
    if (Math.abs(root.viewScale - root.zoomFactor) > 0.0001) return
    root._commitZoomAnchor()
    // Fit mode changes the binding that is publishing this scale.
    Qt.callLater(root._settleFitMode)
  }

  function _commitZoomAnchor() {
    // The change handler can run before the live pan bindings see the scale.
    // Project the anchor at the landed scale, including when motion snaps.
    root.panX = img.anchorPanX(root.viewScale)
    root.panY = img.anchorPanY(root.viewScale)
    root._zoomAnchored = false
  }

  // When a drag, turn or reset takes over, freeze the scale at the same
  // frame where the live pan becomes the committed one.
  function _zoomCommit() {
    if (!root._zoomAnchored) return
    root._commitZoomAnchor()
    if (!root.fitToWindow) root.zoomFactor = root.viewScale
  }

  // Capture the picture point under the pointer from the LIVE transform, so a
  // gesture that starts during another one anchors on what is visible rather
  // than on a target that was never reached.
  function _beginZoomAnchor(px, py, atScale) {
    if (!(atScale > 0)) return false
    const a = root.rotationAnim * Math.PI / 180
    const c = Math.cos(a)
    const s = Math.sin(a)
    const dx = px - viewport.width / 2 - img.panLiveX
    const dy = py - img.fitCenterY - img.panLiveY
    root._zoomLocalX = (dx * c + dy * s) / atScale
    root._zoomLocalY = (-dx * s + dy * c) / atScale
    root._zoomAnchorX = px
    root._zoomAnchorY = py
    root._zoomAnchored = true
    return true
  }
  // Reset-to-fit travels the picture back to centre instead of teleporting
  // the pan. Dragging stops the animation on its first press, so the hand
  // always owns the image while it is held.
  property ParallelAnimation panResetAnim: ParallelAnimation {
    NumberAnimation {
      target: root
      property: "panX"
      to: 0
      duration: Ui.normalMs
      easing.type: Easing.OutCubic
    }
    NumberAnimation {
      target: root
      property: "panY"
      to: 0
      duration: Ui.normalMs
      easing.type: Easing.OutCubic
    }
  }

  function _animatePanToZero() {
    root._zoomCommit()
    if (!root.animOn) {
      root.panResetAnim.stop()
      root.panX = 0
      root.panY = 0
      return
    }
    root.panResetAnim.restart()
  }

  // ---- editing ----
  // Non-destructive until Save: the grade, the ink and the rotation live in
  // these properties and are baked only by the export canvas. Done keeps
  // them; a file change or a successful save drops them.
  property bool editMode: editPrefs.edit === true
  property bool _editPanelUsed: false
  onHasFileChanged: root._noteEditPanelUse()
  function _noteEditPanelUse() {
    if (root.editMode && root.hasFile) root._editPanelUsed = true
  }
  // Screenshot annotation session. The flow id is the service's answer id;
  // -1 means this is an ordinary viewer session. The save path is the one
  // reserved by a deferred capture; an empty path means Save must offer Save
  // As, because a direct annotation never overwrites its source.
  property int annotateFlowId: -1
  property string annotateSavePath: ""
  readonly property bool annotateSession: root.annotateFlowId >= 0
  // The ordinary viewer's ink settings, parked while a capture session uses
  // its own set. Restoring them keeps a screenshot annotation from changing
  // the next picture's brush.
  property var _annotateNormalSettings: null
  // Read through a sanitizer so a stale or hand-edited preference cannot
  // select a tool this surface does not carry.
  property string editTool: root._storedTool()
  // The custom ink survives the window: the picker seeds its HSV triple from
  // this the next time it opens, so the last picked color is still there.
  property string editInk: root._storedInk()
  // The custom tile's own color, kept apart from the active ink. Choosing a
  // palette tile changes the ink, never the last color picked in the dialog.
  property string editCustomInk: root._storedCustomInk()
  property real editPenWidth: Math.max(1, Math.min(32, Number(editPrefs.penWidth) || 3))
  property int editFontSize: 28
  property real adjustBrightness: 0
  property real adjustContrast: 0
  property real adjustSaturation: 0
  readonly property var editAdjust: ({
    brightness: root.adjustBrightness,
    contrast: root.adjustContrast,
    saturation: root.adjustSaturation
  })
  readonly property bool editAdjusted: PhotoAdjust.active(root.editAdjust)
  // Crop is a document-view edit, not a mask: the window shows a window into
  // the source image, annotations are shifted into that window, and the fit
  // and export use the cropped extent. Each application is one undo step; the
  // snapshot carries the source origin, the visible extent and the annotation
  // history at that moment.
  property real cropOffsetX: 0
  property real cropOffsetY: 0
  property real cropViewW: 0
  property real cropViewH: 0
  property var cropDraft: null
  property bool cropActive: false
  readonly property bool cropApplied: root.cropViewW > 0 && root.cropViewH > 0
  property var cropUndoStack: []
  property var cropRedoStack: []
  // A crop commit and a crop undo both replace the document extent. The fit
  // target jumps with it, so the one transition that has to be tweened is the
  // fit itself: hold the old scale for a frame, then let viewScale grow or
  // shrink into the new fit. The flag exists only for that window.
  property bool _cropZoomTransition: false
  property Timer cropZoomSettle: Timer {
    interval: Ui.normalMs + 30
    repeat: false
    onTriggered: root._cropZoomTransition = false
  }

  // Start a session handed over by the screenshots service. The viewer owns
  // the window and the edit state; the service owns the flow and waits for
  // exactly one noteSaved or noteCancelled callback.
  function beginAnnotation(url, savePath, flowId) {
    const id = Number(flowId)
    const path = root.pathOf(root._normalizeInput(url))
    if (!(id > 0) || path === "" || Meta.isMedia(path) || root._destroying
        || root.exportBusy || root.copyBusy) return false
    if (root.annotateSession) {
      if (root.annotateFlowId === id) return false
      root._finishAnnotation("")
    }
    // Capture the ordinary settings BEFORE openPath. Opening a file runs
    // discardEdits, which retires an eraser selection when the new document
    // has no ink; reading the settings afterwards would save that sanitized
    // tool as the user's ordinary one.
    const normal = {
      tool: root.editTool,
      ink: root.editInk,
      customInk: root.editCustomInk,
      penWidth: root.editPenWidth,
      fontSize: root.editFontSize
    }
    // Publish the session before the path change: _noteRecent reads the path
    // in the same tick and a capture temp must not enter the welcome shelf.
    root.annotateFlowId = id
    root.annotateSavePath = String(savePath ?? "")
    // A capture is one still, not a folder to browse: slideshow and strip do
    // not belong to this session, and the temp never enters recents.
    root.stopSlideshow()
    root.slideOpen = false
    root.stripHovered = false
    root._forgetRecent(path)
    if (!root.openPath(url)) {
      root.annotateFlowId = -1
      root.annotateSavePath = ""
      return false
    }
    root._annotateNormalSettings = normal
    root.editTool = root._storedAnnotateTool()
    root.editInk = root._storedAnnotateInk()
    root.editCustomInk = root._storedAnnotateCustomInk()
    root.editPenWidth = root._storedAnnotatePenWidth()
    root.editMode = true
    Qt.callLater(function() {
      if (root.annotateFlowId === id && root.win.visible) root.win.requestActivate()
    })
    return true
  }

  // The one answer this session gives the capture service. Persist its brush,
  // hand the ordinary settings back, then clear the id so the window's own
  // destruction (which lands on the close settle) cannot send a second,
  // contradictory outcome.
  function _finishAnnotation(path) {
    const id = root.annotateFlowId
    if (id < 0) return false
    root._flushAnnotatePrefs()
    const normal = root._annotateNormalSettings
    root._annotateNormalSettings = null
    if (normal !== null && normal !== undefined) {
      const tool = String(normal.tool ?? "brush")
      // The ordinary document is fresh after the annotation reset, so an
      // eraser saved against the previous document has nothing to erase and
      // would leave its tile disabled.
      root.editTool = tool === "eraser" && !annotations.hasInk ? "brush" : tool
      root.editInk = String(normal.ink ?? "#ff5555")
      root.editCustomInk = String(normal.customInk ?? normal.ink ?? "#ff5555")
      root.editPenWidth = Number(normal.penWidth) || 3
      root.editFontSize = Number(normal.fontSize) || 28
    }
    root.editMode = false
    root.annotateFlowId = -1
    root.annotateSavePath = ""
    const saved = String(path ?? "")
    vbMediaPlayer.annotationDone(id, saved)
    return true
  }

  function cancelAnnotation(flowId) {
    if (root.annotateFlowId !== flowId) return false
    return root._finishAnnotation("")
  }

  function _storedTool() {
    const t = String(editPrefs.tool ?? "brush")
    return AnnotationCatalog.VIEWER_TOOLS.indexOf(t) >= 0 ? t : "brush"
  }

  // The ink is a #rrggbb everywhere it is offered (palette, picker and code
  // field), so a stored value that is not one is a stale or hand-edited entry
  // and falls back to the original red rather than reaching the painter.
  function _storedInk() {
    const ink = String(editPrefs.ink ?? "").toLowerCase()
    return /^#[0-9a-f]{6}$/.test(ink) ? ink : "#ff5555"
  }

  // The custom slot is stored separately so a palette click cannot rewrite
  // it. Older state has no custom slot yet, so the saved ink seeds it once.
  function _storedCustomInk() {
    const custom = String(editPrefs.customInk ?? "").toLowerCase()
    return /^#[0-9a-f]{6}$/.test(custom) ? custom : root._storedInk()
  }

  // Capture annotations keep their own brush state. The ordinary tool, ink and
  // width stay untouched, so a screenshot does not dictate how the viewer
  // marks up a photo later (and vice versa).
  function _storedAnnotateTool() {
    const t = String(editPrefs.annotateTool ?? "brush")
    // A new capture has no ink to erase and should accept a drawing gesture.
    return t !== "eraser" && t !== "pan" && AnnotationCatalog.VIEWER_TOOLS.includes(t)
      ? t : "brush"
  }

  function _storedAnnotateInk() {
    const ink = String(editPrefs.annotateInk ?? "").toLowerCase()
    return /^#[0-9a-f]{6}$/.test(ink) ? ink : "#ff5555"
  }

  function _storedAnnotateCustomInk() {
    const custom = String(editPrefs.annotateCustomInk ?? "").toLowerCase()
    return /^#[0-9a-f]{6}$/.test(custom) ? custom : root._storedAnnotateInk()
  }

  function _storedAnnotatePenWidth() {
    return Math.max(1, Math.min(32, Number(editPrefs.annotatePenWidth) || 3))
  }

  // Erasing the last mark disables the eraser tile. Leaving it selected would
  // show a session with no active tool, so hand the pointer back to Move in the
  // same beat. The watch is an explicit property because this holder is a
  // QtObject with no default child slot.
  property Connections inkWatch: Connections {
    target: annotations

    function onHasInkChanged() {
      if (root.editTool === "eraser" && !annotations.hasInk)
        root.setEditTool("pan")
    }
  }

  // The incoming file's fit is a decode-time fact, not a resetView-time one.
  // Keep the snap through Ready, then release it on the following tick once
  // the new source size has propagated. The timer is the fallback for a source
  // that never changes status (reopening the same URL).
  property Connections imageWatch: Connections {
    target: img

    function onStatusChanged() {
      // Backend presentation taking over: the frontend decoder's Error
      // edge with a landed backend probe means libvips owns this
      // file's pixels (a format Qt has no reader for, or one its
      // allocation limit rejected). Setting the latch flips
      // _tilesMode, which clears the static source — so this fires
      // once per path change. A file both decoders reject keeps the
      // load-error line (TileGrid.failed).
      if (img.status === Image.Error && !root.isMedia && !root.isAnimated
          && !root.isVector && root.backend !== null && root.backend !== undefined
          && root._imageInfo !== null && root._imageInfoPath === root.currentPath
          && root.currentPath !== "")
        root._backendOnlyPath = root.currentPath
      // The info probe waits for a photo decode. A rail that is already open
      // when the next file is picked must ask again here; the path change ran
      // while the new decoder was still Loading and deferred the probe.
      if (img.status === Image.Ready || img.status === Image.Error) root.refreshInfo()
      if (!root._switchingFile) return
      if (img.status !== Image.Ready && img.status !== Image.Error) return
      root._snapViewScale = true
      const seq = root._switchSeq
      Qt.callLater(function() { root._settleSwitch(seq) })
    }
  }

  // The backend-presentation reveal edge: TileGrid pixels landing is
  // this path's Ready equivalent (see _settleSwitch's tiles branch).
  property Connections tilesWatch: Connections {
    target: tilesGrid

    function onReadyChanged() {
      if (tilesGrid.ready) root._settleSwitch(root._switchSeq)
    }
  }

  // Persist writes are coalesced: dragging the pen-width slider is a stream of
  // values, not a stream of preference files. A close flushes the pending pair
  // in Component.onDestruction.
  property Timer editPrefsSave: Timer {
    interval: 300
    repeat: false
    onTriggered: root._flushEditPrefs()
  }
  onEditToolChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onEditPenWidthChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onEditInkChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onEditCustomInkChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onEditModeChanged: {
    root._noteEditPanelUse()
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onStripOpenChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onInfoOpenChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }

  function _flushEditPrefs() {
    if (editPrefsSave !== null) editPrefsSave.stop()
    const payload = {
      autoHide: root.autoHideChrome,
      slideMs: root.slideMs,
      slideFolder: root.slideFolder,
      // The session-level toggles are remembered like the ink and the tool:
      // the next launch starts in the same shape the last one ended in.
      strip: root.stripOpen,
      info: root.infoOpen
    }
    if (root.annotateSession) {
      // A capture has its own brush state. Writing it into the ordinary keys
      // would make the next browsed photo inherit the screenshot brush.
      payload.annotateTool = root.editTool
      payload.annotateInk = root.editInk
      payload.annotateCustomInk = root.editCustomInk
      payload.annotatePenWidth = root.editPenWidth
    } else {
      payload.tool = root.editTool
      payload.ink = root.editInk
      payload.customInk = root.editCustomInk
      payload.penWidth = root.editPenWidth
      payload.edit = root.editMode
    }
    ShellState.updateSection("mediaPlayer", payload)
  }

  function _flushAnnotatePrefs() {
    ShellState.updateSection("mediaPlayer", {
      annotateTool: root.editTool,
      annotateInk: root.editInk,
      annotateCustomInk: root.editCustomInk,
      annotatePenWidth: root.editPenWidth
    })
  }

  // Functions, not bindings: a root-level binding that reads an id nested
  // inside the window is evaluated before that object exists, and a failed
  // read is not re-run when it appears. The panel and save paths call these
  // after the viewport (and its annotation surface) is built.
  function hasEdits() {
    // Edits outlive the edit session on purpose: Done leaves the work available
    // to Save, so the close guard and the Save action must read the document,
    // not whether the dock is currently open.
    // A live preview is visible markup too. If a release was ever missed the
    // preview would otherwise be permanent and no reset path would see it.
    return annotations.dirty || annotations.textActive
      || annotations.preview !== null || root.cropApplied
      || root.rotationNormalized !== 0 || root.editAdjusted
  }
  function docW() { return Math.max(1, img.width) }
  function docH() { return Math.max(1, img.height) }
  // The whole decoded source, unlike docW/docH which are the visible crop.
  // The blur plate covers the source and the crop offset indexes into it.
  function sourceW() { return Math.max(1, img.sourceW) }
  function sourceH() { return Math.max(1, img.sourceH) }

  // ---- blur plate ----
  // One blurred copy of the picture, grabbed once per file/session. The screen
  // layer crops it into regions and the export canvas draws from the same file,
  // so the preview and the saved image cannot disagree. The plate is bounded to
  // 2048px on its long side because blur is low-frequency.
  //
  // The plate spans the full source, not docW/docH: cropping changes the
  // visible document but must not re-stretch the plate or move every already
  // blurred region. Regions add cropOffsetX/Y when sampling, and the export
  // draws the plate at the full source size under the same offset.
  readonly property int blurPlateMax: 2048
  readonly property real blurPlateK: AnnotationPaint.blurPlateScale(
    root.sourceW(), root.sourceH(), root.blurPlateMax)
  readonly property int blurPlateW: AnnotationPaint.blurPlateSide(root.sourceW(), root.blurPlateK)
  readonly property int blurPlateH: AnnotationPaint.blurPlateSide(root.sourceH(), root.blurPlateK)
  property string blurPlateUrl: ""
  property string _blurPlatePath: ""
  // Backend (libvips shrink-on-load) plate for tiled large images: the
  // frontend must not full-decode a huge PNG just to derive the plate.
  property string _plateThumbUrl: ""
  property string _plateThumbPath: ""
  property bool _blurPlatePending: false
  property bool _blurPlateDone: false
  // Armed when the blur tool is actually in use. Building the plate is a
  // second decode of the photo plus a GPU blur and a grab, and doing it just
  // because Edit opened spent that on sessions that never blur - and raced
  // the picture's own decode on every file switch from the dock.
  property bool _blurNeeded: false
  property int _blurPlateTries: 0
  property int _blurPlateSeq: 0

  function _resetBlurPlate() {
    root._blurPlateSeq++
    if (typeof blurPlateTimer !== "undefined") blurPlateTimer.stop()
    root.blurPlateUrl = ""
    root._blurPlateDone = false
    root._blurPlatePending = false
    root._blurNeeded = false
    root._blurPlateTries = 0
    if (root._blurPlatePath !== "") {
      Exec.rm(root._blurPlatePath)
      root._blurPlatePath = ""
    }
  }

  function _ensureBlurPlate() {
    if (!root.hasFile) return
    // Only the blur tool arms the plate during editing. An export that is
    // already waiting for a committed blur region is different: the user may
    // have switched tools or closed the dock, and the save still needs the
    // same plate the preview used.
    const exportWaiting = root.exporter.blurWaiting
    if (!exportWaiting && (!root.editMode || root.editTool !== "blur")) return
    // Tiled large images derive the plate from the backend's
    // shrink-on-load thumbnail, never a frontend full decode.
    if (root._tilesMode && root._plateThumbUrl === "" && root._plateThumbPath !== root.currentPath
        && root.backend !== null && root.backend !== undefined) {
      const path = root.currentPath
      root._plateThumbPath = path
      root.backend.imageThumb(path, 2048, function(result) {
        if (root.currentPath !== path) return
        const file = String(result?.path ?? "")
        if (file !== "") {
          root._plateThumbUrl = Paths.toFileUrl(file)
          root._ensureBlurPlate()
        }
      }, function() { root._plateThumbPath = "" })
      return
    }
    root._blurNeeded = true
    if (root._blurPlateDone || root._blurPlatePending) return
    root._blurPlateTries = 0
    if (typeof blurPlateTimer !== "undefined") blurPlateTimer.restart()
  }

  // A wait armed by the exporter owns the busy state until the plate
  // lands. Every way the plate can fail must land here: releasing the
  // wait without this would leave Save or Copy spinning forever, and the
  // close prompt that asked for the save would never return. The
  // exporter settles its flags and emits finished; _exportFinished owns
  // the notify/close-prompt settlement from there.
  function _failBlurExport(message) {
    root._blurPlatePending = false
    return root.exporter.plateFailed()
  }

  function _retryBlurPlate() {
    if (root._blurPlateTries >= 20) {
      root._blurPlatePending = false
      root._failBlurExport("Could not save: blur layer unavailable")
      return
    }
    root._blurPlateTries++
    if (typeof blurPlateTimer !== "undefined") blurPlateTimer.restart()
  }

  function _grabBlurPlate() {
    if (root._destroying || root._blurPlatePending || root._blurPlateDone) return
    if (!root.editMode && !root.exporter.blurWaiting) return
    // A blur narrower than the effect's useful kernel cannot make a plate at
    // all. Retrying cannot change that, so an export waiting on one has to
    // fail now instead of holding the busy state through twenty timer ticks.
    if (root.blurPlateW < 16 || root.blurPlateH < 16) {
      root._blurPlatePending = false
      root._failBlurExport("Could not save: image is too small to blur")
      return
    }
    if (typeof blurSource === "undefined" || typeof blurPlate === "undefined") {
      root._failBlurExport("Could not save the edited image")
      return
    }
    if (blurSource.status !== Image.Ready
      || blurSource.sourceSize.width !== root.blurPlateW
      || blurSource.sourceSize.height !== root.blurPlateH) {
      root._retryBlurPlate()
      return
    }
    const path = root.runtimeDir + "/media-player-blur-" + Date.now() + ".png"
    const seq = root._blurPlateSeq
    root._blurPlatePending = true
    const grabbed = blurPlate.grabToImage(function(result) {
      if (root._destroying || seq !== root._blurPlateSeq) {
        Exec.rm(path)
        return
      }
      root._blurPlatePending = false
      if (result === null || result === undefined
        || typeof result.saveToFile !== "function"
        || result.saveToFile(path) === false) {
        // A grab that produced no PNG may still have opened (or partially
        // written) the temp; the retry owns a fresh path, so remove this one.
        Exec.rm(path)
        root._retryBlurPlate()
        return
      }
      if (root._blurPlatePath !== "") Exec.rm(root._blurPlatePath)
      root._blurPlatePath = path
      root._blurPlateDone = true
      root.blurPlateUrl = Paths.toFileUrl(path)
      if (root.exporter.blurWaiting) {
        if (root.exporter.plateReady()) return
        // The plate is ready but the export could not start. The failure
        // path still owns the wait's busy state and the close prompt.
        root._failBlurExport("Could not save the edited image")
      }
    }, Qt.size(root.blurPlateW, root.blurPlateH))
    if (!grabbed) {
      // The grab never started, so no completion is coming. Release the
      // pending slot before arming the retry; otherwise the guard at the top
      // of this function swallows every later attempt.
      root._blurPlatePending = false
      root._retryBlurPlate()
    }
  }

  // The one modal surface. "close" asks about unsaved work, "overwrite" asks
  // before replacing a file, and "save" is the aligned Save As form.
  property string dialogMode: ""
  // The kind stays readable through the exit tween, after dialogMode has
  // already been cleared and the form would otherwise swap its copy mid-fade.
  property string dialogKind: ""
  readonly property bool _dialogMounted: root.dialogMode !== "" || root.dialogReveal > 0
  property real dialogReveal: root.dialogMode !== "" ? 1 : 0
  Behavior on dialogReveal {
    enabled: root.animOn
    Glide { ms: Ui.normalMs }
  }
  onDialogModeChanged: {
    if (root.dialogMode !== "") root.dialogKind = root.dialogMode
  }
  property string pendingOverwriteTarget: ""
  property bool _closeAfterSave: false
  property bool _homeAfterSave: false
  property bool _homePending: false
  property bool _saveCheckBusy: false
  property string saveFolder: ""
  property string saveName: ""
  property string saveError: ""
  property int _saveProbeSeq: 0
  property bool _destroying: false
  // A close asked for while the copy export owned the document. It waits for
  // the clipboard publish (or prompts if that fails) instead of being consumed
  // by a branch that only knows about saves.
  property bool _closeAfterCopy: false
  readonly property string runtimeDir: Paths.vibraniumRuntime

  onCurrentPathChanged: {
    root._applyPendingPlayback()
    root.refreshInfo()
    root._noteRecent()
    root._fetchImageInfo()
  }

  // Large-image presentation: the backend probes header dimensions
  // without decoding; past the threshold below the frontend never
  // decodes the full source (Qt's image allocation limit rejects it
  // outright above ~256 MiB decoded). Ordinary images pay one header
  // probe (~ms) and then take the existing single-decode path.
  property var _imageInfo: null
  property string _imageInfoPath: ""
  property bool _imageInfoPending: false
  // Set on the frontend decoder's own Error edge (see imageWatch):
  // Qt rejected this file but the backend probe landed, so libvips
  // owns its pixels. Cleared by _fetchImageInfo on every path change.
  property string _backendOnlyPath: ""
  // Backend presentation (preview + tiles) owns the stage when any of
  // these holds: the source exceeds one frontend decode (the pixel
  // bounds), it is wider-than-8-bit scene data the backend stretches
  // to display range (needsStretch — a frontend decode would clamp or
  // truncate it, and the strip thumbnails already show the backend
  // rendering), or the frontend decoder rejected it (_backendOnlyPath).
  readonly property bool _tilesMode: !root.isMedia && !root.isAnimated && !root.isVector
    && root._imageInfo !== null && root._imageInfoPath === root.currentPath
    && root.currentPath !== ""
    && (Number(root._imageInfo.width ?? 0) * Number(root._imageInfo.height ?? 0) > 32000000
      || Math.max(Number(root._imageInfo.width ?? 0), Number(root._imageInfo.height ?? 0)) > 8192
      || root._imageInfo.needsStretch === true
      || root._backendOnlyPath === root.currentPath)

  // Probe attempts are bounded-retryable: a transient failure at open
  // (backend still starting after a reload, queue busy at folder
  // open) must not be terminal, because the fallback it releases —
  // a full frontend decode — is exactly what huge files cannot
  // survive. Retries ride the backend-ready edge when there is one;
  // the timer covers busy rejections, which have no ready edge (the
  // documented fallback case). The pending gate stays up across
  // backoff so no doomed decode starts between attempts.
  property int _imageInfoTries: 0
  property string _probePath: ""
  // Attempt identity + in-flight flag: a superseded attempt's late
  // error must never touch state its replacement now owns.
  property int _probeSeq: 0
  property bool _probeInFlight: false
  readonly property bool _probeWanted: !root.isMedia && !root.isAnimated
    && !root.isVector && root.currentPath !== "" && root.hasFile
    && root.backend !== null && root.backend !== undefined

  property Timer _probeRetryTimer: Timer {
    interval: 600
    repeat: false
    onTriggered: {
      if (root._probeWanted && root.currentPath === root._probePath
          && root._imageInfo === null && !root._probeInFlight)
        root._probeImageInfo()
    }
  }

  property Connections backendReadyWatch: Connections {
    target: root.backend

    function onReadyChanged() {
      if (root.backend?.ready && root._probeWanted && root._imageInfo === null
          && !root._imageInfoPending && root._imageInfoTries < 3)
        root._probeImageInfo()
    }
  }

  function _fetchImageInfo() {
    root._imageInfoTries = 0
    root._probeImageInfo()
  }

  function _probeImageInfo() {
    root._imageInfo = null
    root._imageInfoPath = ""
    root._backendOnlyPath = ""
    root._plateThumbUrl = ""
    root._plateThumbPath = ""
    if (!root._probeWanted) {
      root._imageInfoPending = false
      return
    }
    const path = root.currentPath
    root._probePath = path
    root._imageInfoTries++
    root._imageInfoPending = true
    root._probeInFlight = true
    const seq = ++root._probeSeq
    const requestId = root.backend.imageInfo(path, function(result) {
      if (seq !== root._probeSeq || root.currentPath !== path) return
      root._probeInFlight = false
      root._imageInfoPending = false
      root._imageInfoTries = 0
      root._imageInfo = result
      root._imageInfoPath = path
    }, function(error) {
      if (seq !== root._probeSeq || root.currentPath !== path) return
      root._probeInFlight = false
      const code = String(error?.code ?? "unknown")
      console.warn("media-player: imageInfo failed for", path, "(" + code + ")")
      root._probeFailed(path, code)
    })
    // A synchronously rejected request (queue full, backend stopping)
    // never calls back: take the same bounded-retry path as an
    // answered failure instead of releasing the gate for good.
    if (requestId === 0) {
      root._probeInFlight = false
      if (root.currentPath === path) root._probeFailed(path, "busy")
      else root._imageInfoPending = false
    }
  }

  function _probeFailed(path, code) {
    root._imageInfo = null
    root._imageInfoPath = ""
    // "superseded" means a newer fetch already owns this path; every
    // other failure is worth bounded retries (the probe is cached
    // lane-side on success, and header probes fail fast on truly
    // unreadable files, so the bound costs little there).
    if (code !== "superseded" && root._imageInfoTries < 3) {
      root._probeRetryTimer.restart()
      return
    }
    root._imageInfoPending = false
  }

  // The welcome screen's shelves. Paths, not urls: the lists are shared with
  // the exporter and the clipboard verbs, which all speak filesystem paths.
  // True while the current picture belongs to a folder opened from the
  // welcome. Individual frames of that session stay out of the file shelf.
  property bool _folderSession: false

  // A JSON array read back from AppState is a sequence wrap, so
  // Array.isArray is false for exactly the values that came from disk while it
  // is true for the JS arrays this window writes in the same session. One JSON
  // round trip normalizes both spellings before either shelf reads them.
  function _pathList(value) {
    if (value === null || value === undefined) return []
    let list = value
    if (!Array.isArray(list)) {
      try { list = JSON.parse(JSON.stringify(list)) } catch (e) { return [] }
    }
    if (!Array.isArray(list)) return []
    const out = []
    for (let i = 0; i < list.length; i++) {
      const path = String(list[i] ?? "")
      if (path !== "") out.push(path)
    }
    return out
  }

  function _recentPathList(value) {
    const list = root._pathList(value)
    return list.length > 8 ? list.slice(0, 8) : list
  }

  property ListModel recentModel: ListModel {}
  property ListModel recentFolderModel: ListModel {}

  // Model moves keep existing thumbnails and folder listings alive when the
  // recent order changes.
  function _syncPreviewPaths(model, wanted) {
    if (model === null || model === undefined) return
    let target = 0
    while (target < wanted.length) {
      if (target < model.count
          && String(model.get(target).path) === wanted[target]) {
        target++
        continue
      }
      let found = -1
      for (let i = target + 1; i < model.count; i++) {
        if (String(model.get(i).path) === wanted[target]) {
          found = i
          break
        }
      }
      if (found >= 0) {
        model.move(found, target, 1)
      } else {
        model.insert(target, { path: wanted[target] })
      }
      target++
    }
    while (model.count > wanted.length) model.remove(model.count - 1)
  }

  readonly property var recentFiles: root._recentPathList(root.editPrefs.recent)
  onRecentFilesChanged: root._syncPreviewPaths(root.recentModel, root.recentFiles)
  readonly property var recentFolders: root._recentPathList(root.editPrefs.folders)
  onRecentFoldersChanged: root._syncPreviewPaths(root.recentFolderModel, root.recentFolders)

  function _removeRecentFolder(path) {
    const list = root._pathList(root.editPrefs.folders)
    const target = String(path ?? "")
    const next = []
    let removed = false
    for (let i = 0; i < list.length; i++) {
      if (list[i] === target) removed = true
      else next.push(list[i])
    }
    if (!removed) return false
    ShellState.updateSection("mediaPlayer", { folders: next })
    return true
  }

  // A capture temp never belongs on the welcome shelf. The annotation session
  // already suppresses new entries; this also clears a stale entry from an
  // earlier build that recorded the same path.
  function _forgetRecent(path) {
    const target = String(path ?? "")
    if (target === "") return false
    const previous = root._pathList(root.editPrefs.recent)
    const next = []
    let removed = false
    for (let i = 0; i < previous.length; i++) {
      if (previous[i] === target) removed = true
      else next.push(previous[i])
    }
    if (!removed) return false
    ShellState.updateSection("mediaPlayer", { recent: next })
    return true
  }

  function _noteRecentFolder(dir) {
    const path = String(dir ?? "")
    if (path === "") return
    const previous = root._pathList(root.editPrefs.folders)
    const list = [path]
    for (let i = 0; i < previous.length && list.length < 8; i++) {
      if (previous[i] !== path) list.push(previous[i])
    }
    if (previous.length === list.length && previous[0] === path) return
    ShellState.updateSection("mediaPlayer", { folders: list })
  }

  // One entry per file actually shown, newest first, capped at eight. A path
  // is written only when it displaces something, so opening the same file
  // twice does not rewrite the section for nothing.
  function _noteRecent() {
    // A folder opened from the welcome is a browsing session: the first frame
    // and every neighbour the arrows or the strip visit belong to that
    // folder, not to the welcome's one-file-per-thumbnail shelf. A slideshow
    // is the same kind of session on a timer, and a screenshot annotation is a
    // capture flow, not a picture the user chose to reopen.
    if (root._folderSession || root.slideActive || root.annotateSession) return
    const path = root.currentPath
    if (path === "") return
    // Pasted pictures and other working files live under the runtime dir and
    // are removed with the session; a shelf entry for one would always be a
    // dead card. This also covers the instant before `_pasteSource` is set.
    if (path === root._pasteSource || path.startsWith(root.runtimeDir + "/")) return
    const previous = root._pathList(root.editPrefs.recent)
    const list = [path]
    for (let i = 0; i < previous.length && list.length < 8; i++) {
      if (previous[i] !== path) list.push(previous[i])
    }
    if (previous.length === list.length && previous[0] === path) return
    ShellState.updateSection("mediaPlayer", { recent: list })
  }
  onInfoRevealChanged: {
    if (!root.infoReveal) return
    root._infoPanelUsed = true
    root.refreshInfo()
  }

  // ------------------------------------------------------------ clipboard
  // The welcome screen can open a clipboard image or a clipboard path. The
  // list-types probe is cheap and runs on the welcome screen plus on demand
  // from Ctrl+V; the Paste button is disabled until a complete answer lands.
  property string clipboardKind: ""
  property string clipboardMime: ""
  property string clipboardPath: ""
  property int _clipboardSeq: 0
  property bool pasteBusy: false
  // Ctrl+V asks the clipboard probe for an answer and then completes itself.
  // Hovering the welcome actions also refreshes, but must not paste on its own.
  property bool _pasteRequested: false
  // False until the first probe has produced a verdict. The button stays
  // live during that window so a click can ask the clipboard itself instead
  // of being refused because the last hovered-state answer was stale.
  property bool clipboardProbed: false
  readonly property bool canPasteClipboard: !root.pasteBusy
    && (root.clipboardKind !== "" || !root.clipboardProbed)

  function refreshClipboard() {
    root._clipboardSeq++
    root.clipboardProbed = false
    root.clipboardKind = ""
    root.clipboardMime = ""
    root.clipboardPath = ""
    const types = VbHost.clipboardMimeTypes()
    const mime = Meta.pasteMime(types.join(" "))
    if (mime !== "") {
      root.clipboardMime = mime
      root.clipboardKind = "image"
      root._finishPasteRequest()
      return
    }
    let raw = VbHost.clipboardTextForMime("text/uri-list")
    if (raw === "") raw = VbHost.clipboardText
    const candidate = Meta.clipboardPath(raw)
    if (candidate !== "") {
      const info = VbHost.statPath(candidate)
      if (info && info.ok === true && info.isFile === true) {
        root.clipboardPath = candidate
        root.clipboardKind = "path"
      }
    }
    root._finishPasteRequest()
  }

  // A shortcut has to wait for the same asynchronous probe the button uses.
  // Keep the request pending through the probe chain and only clear it once
  // there is something to paste, or once the probe has proved there is not.
  function _finishPasteRequest() {
    root.clipboardProbed = true
    if (!root._pasteRequested) return
    root._pasteRequested = false
    if (root.clipboardKind === "") {
      Exec.notify("Media Player", "Clipboard has no media", {
          app: "Media Player", replaceId: 7, timeoutMs: 3000
        })
        return
      }
    root.pasteClipboard()
  }

  function requestPaste() {
    if (root.pasteBusy) return
    // A paste replaces the open document. It is a welcome-screen verb: a
    // screenshot annotation owns its document until the capture service hears
    // an answer, and an edit session may carry marks the user has not saved.
    if (root.annotateSession || root.editMode || root.hasEdits()) return
    root._pasteRequested = true
    root.refreshClipboard()
  }

  // The temp file the window is showing, and the temp a paste is writing.
  // They are separate facts: starting a second paste must not delete the
  // picture already on screen before the new bytes have landed.
  property string _pasteSource: ""
  property string _pasteTemp: ""
  // True while the open picture came from binary clipboard data rather than a
  // file the user owns. Saving copies the image bytes for it; every other
  // save offers the saved path as text.
  property bool _clipboardImageSource: false

  function pasteClipboard() {
    if (root.pasteBusy) return
    if (root.annotateSession || root.editMode || root.hasEdits()) return
    // A direct click on Paste must not depend on an earlier hover having
    // finished a probe. With no verdict yet, ask now and let the probe's
    // completion call back into this function.
    if (root.clipboardKind === "" && !root._pasteRequested) {
      root.requestPaste()
      return
    }
    if (root.clipboardKind === "path") {
      if (root.clipboardPath !== "") root.openPath(root.clipboardPath)
      return
    }
    if (root.clipboardKind !== "image" || root.clipboardMime === "") return
    if (root._pasteTemp !== "") {
      Exec.rm(root._pasteTemp)
      root._pasteTemp = ""
    }
    const path = root.runtimeDir + "/media-player-paste-" + Date.now()
      + "." + Meta.extensionForMime(root.clipboardMime)
    root.pasteBusy = true
    root._pasteTemp = path
    const saved = VbHost.saveClipboardData(root.clipboardMime, path)
    const info = saved && saved.ok === true ? VbHost.statPath(path) : null
    const ok = saved !== null && saved !== undefined && saved.ok === true
      && info !== null && info !== undefined && info.ok === true
      && info.isFile === true && Number(info.size) > 0
    root.pasteBusy = false
    root._pasteTemp = ""
    // Mark the temp before the open publishes currentPath: the recent shelf
    // must not record a file that is deleted when the picture is replaced or
    // the window closes.
    if (ok && !root.annotateSession && !root.editMode && !root.hasEdits()) {
      root._pasteSource = path
      root._clipboardImageSource = true
      if (root.openPath(path)) return
      root._pasteSource = ""
      root._clipboardImageSource = false
    }
    Exec.rm(path)
    // A failed paste does not replace the picture already on screen; its
    // temp source, if any, is still the displayed file.
    root._clipboardImageSource = root._pasteSource !== ""
    Exec.notify("Media Player", "Could not paste the clipboard image", {
      app: "Media Player", replaceId: 7, timeoutMs: 3000
    })
  }

  // ---------------------------------------------------------------- picker
  property string _pickerKind: ""
  property int _pickerId: 0
  property var _pickerAccept: null
  readonly property bool pickBusy: root._pickerId !== 0

  // The portal chooser adapter: one live request,
  // finished(result) with response
  // 0/1/2, and the local FileDialog fallback inside Chooser when
  // no portal frontend owns the bus.
  property Chooser picker: Chooser {
    parentWindow: root.win
  }

  property Connections pickerLink: Connections {
    target: root.picker
    function onFinished(id, result) {
      if (id !== root._pickerId) return
      const accept = root._pickerAccept
      root._pickerId = 0
      root._pickerKind = ""
      root._pickerAccept = null
      if (result?.response === 0 && typeof accept === "function" && root.win.visible)
        accept(result.paths?.[0] ?? "")
    }
  }

  function _openPicker(kind, options, accept) {
    if (root.pickBusy || root._destroying) return false
    root._pickerKind = kind
    root._pickerAccept = accept
    const id = root.picker.open({
      mode: String(options.mode ?? "open"),
      title: String(options.title ?? ""),
      modal: true,
      currentFolder: String(options.path ?? ""),
      currentName: String(options.name ?? ""),
      filters: options.filters ?? []
    })
    if (id === 0) {
      root._pickerKind = ""
      root._pickerAccept = null
      return false
    }
    root._pickerId = id
    return true
  }

  function _abortPicker() {
    if (root._pickerId !== 0) root.picker.cancel(root._pickerId)
    root._pickerId = 0
    root._pickerKind = ""
    root._pickerAccept = null
  }

  function _currentDirectory() {
    return root.currentPath !== "" ? SU.parentDir(root.currentPath) : Paths.home
  }

  function openImagePicker() {
    root._openPicker("image", {
      mode: "open",
      title: "Open Media",
      path: root._currentDirectory(),
      filters: [{ name: "Images, video and audio", globs: Meta.nameFilters(true) }]
    }, function(path) {
      if (root.openPath(path)) root.win.requestActivate()
    })
  }

  function chooseVideoTrimTarget(startMs, endMs) {
    const playback = videoPlayback.item
    const path = root.currentPath
    if (!root.isMedia || playback === null || path === "" || startMs >= endMs) return
    const suggested = path.replace(/\.[^/.]+$/, "") + "-trimmed.mp4"
    const cut = suggested.lastIndexOf("/")
    root._openPicker("video-trim", {
      mode: "save",
      title: "Save video clip",
      path: cut > 0 ? suggested.substring(0, cut) : root._currentDirectory(),
      name: cut >= 0 ? suggested.substring(cut + 1) : "clip-trimmed.mp4",
      filters: [{ name: "MP4 video", globs: ["*.mp4"] }]
    }, function(chosen) {
      if (videoPlayback.item !== playback || root.currentPath !== path || !chosen.startsWith("/")) return
      const target = /\.mp4$/i.test(chosen) ? chosen : chosen + ".mp4"
      playback.saveTrim(path, target, startMs, endMs)
    })
  }

  // Pending folder requests use the inactive listing. The strip stays on
  // the current document's rows until the new listing can be adopted.
  property var _folderRequest: null
  function openFolderPicker() {
    root._openPicker("folder", {
      mode: "folder",
      title: "Open Folder",
      path: root._currentDirectory()
    }, root.openFolder)
  }

  function openFolder(dir) {
    const folder = String(dir ?? "")
    if (!folder.startsWith("/") || root._destroying || root.exportBusy
      || root.annotateSession || root.cropActive || root.hasEdits()) return false
    root._abortPicker()
    root._abortPaste()
    root.stopSlideshow()
    root._cancelHome()
    root._requestFolder(folder, false)
    return true
  }

  function _folderUrl(path) {
    return path === "/" ? "file:///" : Paths.toFileUrl(path)
  }

  function _requestFolder(dir, slideshow) {
    const url = root._folderUrl(dir)
    const model = String(root.folderModel.folder) === url ? root.folderModel
      : (root._usingSecondListing ? firstListing : secondListing)
    const request = { dir, model, url, slideshow }
    root._folderRequest = request
    // A listing already aimed at this folder has no load edge left to wait
    // for. A listing that has to change folders does: settle on its Ready or
    // count edge, never on the status the outgoing folder happened to leave
    // behind.
    if (String(model.folder) === url) {
      root._settleFolderRequest(request)
      return
    }
    model.folder = url
  }

  function _settleFolderRequest(request) {
    if (root._destroying || request === null || request !== root._folderRequest) return
    const model = request.model
    if (model.status !== FolderListModel.Ready || String(model.folder) !== request.url)
      return
    root._folderRequest = null
    if (request.slideshow && !root.slideActive) return
    if (root.exportBusy || root.annotateSession || root.cropActive
      || root.hasEdits() || root._homeTransition) {
      if (request.slideshow) root.stopSlideshow()
      return
    }
    if (model.count === 0) {
      if (request.slideshow) root.stopSlideshow()
      else root._removeRecentFolder(request.dir)
      Exec.notify("Media Player", "No supported media in " + (SU.basename(request.dir) || "/"), {
        app: "Media Player", replaceId: 7, timeoutMs: 3000
      })
      return
    }
    root.currentIndex = -1
    root._usingSecondListing = model === secondListing
    if (!request.slideshow) {
      root._folderSession = true
      root._noteRecentFolder(request.dir)
      if (!root.hasFile) root.stripOpen = true
    }
    root.loadIndex(0)
  }

  // Chrome intent. Tab is the hard hide; the auto-hide toggle enables the
  // pointer-proximity reveal, and fullscreen always uses that reveal.
  property bool uiHidden: false
  property bool autoHideChrome: editPrefs.autoHide === true
  onAutoHideChromeChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }

  // ---- slideshow ----
  // The mode advances the folder on its own clock. Settings survive the
  // demand-loaded window through the same shell state section as the tools.
  readonly property int slideMinMs: 1000
  readonly property int slideMaxMs: 30000
  property int slideMs: Math.max(root.slideMinMs, Math.min(root.slideMaxMs,
    Number(editPrefs.slideMs) || 5000))
  property string slideFolder: String(editPrefs.slideFolder ?? "")
  property bool slideActive: false
  property bool slideOpen: false
  readonly property bool slideFolderBusy: root._pickerKind === "slideshow"
  readonly property bool slideBlockedByEdits: root.hasFile && root.hasEdits()
  onSlideBlockedByEditsChanged: {
    if (!root.slideBlockedByEdits) return
    root.stopSlideshow()
    root.slideOpen = false
  }
  onSlideMsChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }
  onSlideFolderChanged: {
    if (editPrefsSave !== null) editPrefsSave.restart()
  }

  property Timer slideTimer: Timer {
    interval: root.slideMs
    repeat: true
    // A save prompt or an export owns the surface; the picture must not
    // change under either one.
    // A folder that is still loading has no first frame yet; advancing the
    // old rows in that window would flash an unrelated picture.
    running: root.slideActive && !root.exportBusy && root.dialogMode === ""
      && !root.slideFolderBusy && root._folderRequest === null
    onTriggered: root._slideAdvance()
  }
  property bool hoverNearTop: false
  // The strip band is part of the chrome only over the picture. Over a side
  // panel the pointer follows the top bar's own band instead, so brushing a
  // slider never summons the strip (and shifts the panel under the hand).
  property bool hoverNearStrip: false
  property bool hoverNearBottom: false
  property bool toolbarHovered: false
  property bool statusbarHovered: false

  // The folder preview strip. Its height and cell metrics are stated once so
  // the reveal band, the toolbar offset and the strip itself cannot drift.
  property bool stripOpen: editPrefs.strip === true
  property bool stripHovered: false
  // A strip of one is not a strip: it only earns its band and its button when
  // there is somewhere else in the folder to go. The arrows already use this
  // same count > 1 rule.
  readonly property bool stripAvailable: root.hasFile
    && !root.annotateSession && root.folderModel.count > 1
  // The still after this one, ignoring the video/audio rows the folder may
  // now hold. The slideshow reads it for its enablement and its tip; the
  // advance loop below finds the actual index.
  readonly property bool otherImageAvailable: {
    const count = root.folderModel.count
    const current = root.currentIndex
    for (let i = 0; i < count; i++) {
      if (i === current) continue
      if (!Meta.isMedia(String(root.folderModel.get(i, "fileName")))) return true
    }
    return false
  }
  // A show needs somewhere to advance to. A folder that holds only the open
  // frame has no next stop, so the control stays quiet exactly like the
  // strip and the arrows do. A configured folder is its own set and can be
  // started from here; a running show must always be stoppable.
  readonly property bool slideAvailable: root.imageLoaded
    && !root.annotateSession && !root.cropActive
    && !root.slideBlockedByEdits
    && (root.slideActive || root.slideFolder !== ""
      || root.otherImageAvailable)
  readonly property int stripH: 104
  readonly property int stripCellW: 108
  readonly property int stripCellGap: 8
  // Retain the delegates until the moving strip is fully behind its clip.
  readonly property bool _stripMounted: root.stripShown || strip.y > -strip.height

  // `visibility` is the compositor's live value, so a window rule, Alt+F11 or
  // hyprctl can leave fullscreen without leaving a stale internal flag.
  readonly property bool fullscreen: root.win.visibility === Window.FullScreen
  readonly property bool chromeAllowed: !root.uiHidden
  readonly property bool chromePinned: !root.autoHideChrome && !root.fullscreen
  // Only chrome that is always on screen owns layout. Fullscreen and auto-hide
  // bars are overlays even while they are shown.
  readonly property bool chromeReserved: root.chromeAllowed && root.chromePinned
  // Reveal once the pointer reaches the band a bar will occupy, not only its
  // final pixel. The toolbar is 50px tall and the status strip 32px, so the
  // whole landing area is live and the bars are easy to summon. The strip is
  // summoned from the toolbar itself, not from a taller picture band: that
  // band would sit over the top of a fitted image and make it unreachable.
  readonly property int edgeRevealBottom: root.statusBarH
  readonly property bool topbarShown: root.chromeAllowed
    && (root.chromePinned || root.hoverNearTop || root.hoverNearStrip
      || root.toolbarHovered || root.stripHovered || root.slideOpen)
  // The strip lives under the toolbar, so it needs the top bar up; but unlike
  // the bar it is only summoned from the picture, never from a side panel. A
  // pinned chrome keeps it visible as before.
  readonly property bool stripShown: root.stripOpen && root.stripAvailable
    && root.topbarShown
    && (root.chromePinned || root.stripHovered || root.hoverNearStrip)
  onStripShownChanged: if (root.stripShown) root._stripSnapToCurrent()
  // A popover that hangs from a bar must not outlive the bar.
  onTopbarShownChanged: {
    if (!root.topbarShown) root.slideOpen = false
  }
  // The welcome screen has no file facts to report. Keeping the strip off
  // until a picture exists also gives the first open a deliberate reveal: the
  // bar is already at its hidden y when the file lands, then slides up.
  readonly property bool statusbarShown: root.chromeAllowed && root.hasFile && !root.isMedia
    && (root.chromePinned || root.hoverNearBottom || root.statusbarHovered)

  // The bars overlay the picture rather than reserving a band in the layout:
  // that keeps the picture from re-fitting every time a bar slides away. The
  // edit dock is the one part that still reserves width, so opening it
  // refits the image as before. A pinned bar is part of the layout, so the
  // picture fits the band that is actually always covered.
  readonly property int topBarH: 50
  readonly property int statusBarH: 32
  // Breathing room around an automatically fitted picture: the canvas stays
  // visible on every side instead of the frame touching the bars or the
  // window edge. Symmetric, so the fit centre does not move. Fullscreen
  // drops the pad entirely: the picture fits the whole screen and only
  // the aspect mismatch itself leaves bars.
  readonly property int fitPad: root.fullscreen ? 0 : 24
  // The fit and docks follow the chrome's live edge. Reserve that edge
  // only while chrome is pinned; switching dock modes can still animate
  // the reservation when a hovered bar itself does not move.
  readonly property real toolbarInset: Math.max(0, toolbar.y + toolbar.height)
  readonly property real statusInset: Math.max(0, statusbar.height - statusbar.y)
  readonly property real stripInset: Math.max(0, strip.height + strip.y
    + Math.min(0, stripSlot.y))
  property real chromeReservation: root.chromePinned ? 1 : 0
  Behavior on chromeReservation {
    enabled: root.animOn
    Glide { ms: Ui.normalMs }
  }
  readonly property real fitTop: root.hasFile
    ? root.chromeReservation * (root.toolbarInset + root.stripInset) : 0
  readonly property real fitBottom: root.hasFile
    ? root.chromeReservation * root.statusInset : 0
  readonly property int fitTopTarget: root.hasFile && root.chromeReserved
    ? root.topBarH
      + (root.stripAvailable && root.stripOpen ? root.stripH : 0) : 0
  readonly property int fitBottomTarget: root.hasFile && !root.isMedia && root.chromeReserved
    ? root.statusBarH : 0
  // The fit scale has to track the moving bands on every frame. Smoothing it
  // as well would make the picture arrive after the band that caused the move.
  readonly property bool _fitTopMoving:
    Math.abs(root.fitTop - root.fitTopTarget) > 0.5
    || Math.abs(root.fitBottom - root.fitBottomTarget) > 0.5
  readonly property int editDockFullWidth: 320
  property real editDockWidth: root.editMode && root.hasFile && !root.uiHidden
    ? root.editDockFullWidth : 0
  Behavior on editDockWidth {
    enabled: root.animOn
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  readonly property real rightDockWidth: Math.max(root.editDockWidth,
    videoPlayback.item?.adjustmentDockWidth ?? 0)

  // MediaInfo is an optional left column. It slides in over the viewport and
  // gives the picture back its width when it closes; the panel keeps its own
  // full width behind the animated clip, the same construction as the dock.
  property bool infoOpen: editPrefs.info === true
  // Detailed metadata lives in its own service (backend-owned probe,
  // one per file); these projections keep the panel bindings unchanged.
  readonly property bool infoBusy: root.infoService.infoBusy
  readonly property string infoError: root.infoService.infoError
  readonly property var infoData: root.infoService.infoData
  property MediaPlayerInfoService infoService: MediaPlayerInfoService {
    backend: root.backend
    path: root.currentPath
    readyGate: root.isMedia || root.imageReady || img.status === Image.Error
  }
  readonly property int infoDockFullWidth: 300
  property bool _infoPanelUsed: false
  // Let a restored panel wait for the first photo before opening.
  readonly property bool imageReady: root.hasFile
    && (img.status === Image.Ready || (root._tilesMode && tilesGrid.ready))
  onImageReadyChanged: {
    if (root.imageReady)
      VbHost.trace("image-ready")
  }
  // Terminal load failure for the current file: the frontend decoder
  // errored and the backend did not (or could not) take over. The
  // load-error line and the statusbar spinner both key off this.
  readonly property bool _loadFailed: !root.isMedia
    && ((img.status === Image.Error && root._backendOnlyPath !== root.currentPath)
      || (root._tilesMode && tilesGrid.failed && !tilesGrid.ready))
  // A still picture is between open and landed pixels: probe in
  // flight, decoder working, or backend tiles on their way. The
  // statusbar swaps its zoom reading for the busy glyph meanwhile.
  readonly property bool _imageLoading: root.hasFile && !root.isMedia
    && !root.isAnimated && !root.isVector && !root.imageReady && !root._loadFailed
  property bool _awaitInfoFrame: true
  onMediaReadyChanged: {
    if (root.mediaReady) {
      root._awaitInfoFrame = false
      root.refreshInfo()
    }
  }
  // The rail closes for the trip Home because there is no picture to
  // describe, but `infoOpen` is the user's pinned preference, not session
  // geometry: it stays set so the rail returns with the next picture.
  readonly property bool infoReveal: root.infoOpen && root.hasFile
    && !root._homeTransition && !root.uiHidden
    && (!root._awaitInfoFrame || root.mediaReady || root.isMedia)
  // Reserved width for the window's floor even while the rail is waiting for
  // the decode: the floor may be over-estimated for a moment, never under.
  readonly property bool infoPinned: root.infoOpen && root.hasFile
    && !root._homeTransition && !root.uiHidden
  // The edit dock starts at the window's top edge when the bars auto-hide. Its
  // ADJUST heading lives in that first strip; the full toolbar band would also
  // cover Brightness, so the dock gets a shallower reveal band of its own.
  readonly property int editTopReveal: 28
  property real infoDockWidth: root.infoReveal ? root.infoDockFullWidth : 0
  Behavior on infoDockWidth {
    enabled: root.animOn
    Glide { ms: Ui.normalMs }
  }
  // True while the frame itself is moving under the picture: a dock is still
  // sliding to its width, or a turn is still tweening. The fit has to track
  // those on the same frame; smoothing it as well is what delivered the zoom
  // a beat after the shift that caused it. Stated against the targets rather
  // than with extra flags so a compositor-driven resize cannot leave a stale
  // "animating" bit behind.
  readonly property bool _fitDriven: root.fitToWindow
    && (Math.abs(root.editDockWidth
        - (root.editMode && !root.uiHidden ? root.editDockFullWidth : 0)) > 0.5
      || Math.abs(root.infoDockWidth
        - (root.infoReveal ? root.infoDockFullWidth : 0)) > 0.5
      || Math.abs(root.rotationAnim - root.rotationAngle) > 0.01
      || root._fitTopMoving)

  // Context menu. The position is the click point in the content item's
  // coordinates and the card clamps itself against that item, so no card size
  // is guessed at open time.
  property bool menuOpen: false
  property real menuX: 0
  property real menuY: 0

  // The entries, ordered by label length: longest first, shortest last, so the
  // card tapers downward like a reversed pyramid and the widest line is read
  // first. Sorting here rather than in the markup keeps the ladder true when an
  // entry is renamed or added - there is no second list to keep in step.
  readonly property var menuEntries: {
    const entries = [
      { label: "Open containing folder", icon: "file-folder", action: "folder" },
      { label: "Set as wallpaper", icon: "image", action: "wallpaper" },
      { label: "Copy image path", icon: "link", action: "path" },
      { label: "Copy image", icon: "copy", action: "image" }
    ]
    entries.sort((a, b) => b.label.length - a.label.length)
    return entries
  }

  // ------------------------------------------------------------- components

  // -- icon-only toolbar button: a static row control that lightens on hover,
  // dims when disabled, and wears the accent while its mode is active --
  component IconBtn: Rectangle {
    id: ibtn

    property string tip: ""
    property bool active: false
    // Status-bar controls sit on the bottom edge, so their hint opens upward.
    property bool tipAbove: false
    property bool present: true
    property real presence: ibtn.present ? 1 : 0
    property real enabledOpacity: ibtn.enabled ? 1 : Ui.disabledOpacity

    signal clicked()
    signal rightClicked()
    signal middleClicked()

    width: 34
    height: 32
    radius: RoundingPolicy.radius
    Layout.alignment: Qt.AlignVCenter
    Layout.preferredWidth: 34 * ibtn.presence
    Layout.minimumWidth: 0
    Layout.leftMargin: ibtn.parent === toolbarRow ? 5 * ibtn.presence : 0
    visible: ibtn.presence > 0
    clip: ibtn.presence < 1
    opacity: ibtn.presence * ibtn.enabledOpacity
    Behavior on presence {
      enabled: root.animOn
      Glide { ms: Ui.normalMs }
    }
    Behavior on enabledOpacity {
      enabled: root.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    color: !ibtn.enabled ? "transparent"
      : ibtn.active
        ? (ima.pressed ? Ui.tint("accent", 0.32)
          : (ima.containsMouse ? Ui.tint("accent", 0.26) : Ui.tint("accent", 0.18)))
        : (ima.pressed ? Ui.tint("foreground_0", 0.18)
          : (ima.containsMouse ? Ui.tint("foreground_0", 0.12) : "transparent"))
    border.width: ibtn.active ? 1 : 0
    border.color: Ui.tint("accent", 0.55)

    Behavior on color { enabled: root.animOn; ColorAnimation { duration: Ui.fastMs } }
    Behavior on border.width {
      enabled: root.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    Behavior on border.color { enabled: root.animOn; ColorAnimation { duration: Ui.fastMs } }

    MouseArea {
      id: ima

      anchors.fill: parent
      enabled: ibtn.enabled && ibtn.present
      hoverEnabled: ima.enabled
      acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
      cursorShape: Qt.ArrowCursor

      onClicked: function(mouse) {
        if (mouse.button === Qt.MiddleButton)
          ibtn.middleClicked()
        else if (mouse.button === Qt.RightButton)
          ibtn.rightClicked()
        else
          ibtn.clicked()
      }
    }

    Accessible.role: Accessible.Button
    Accessible.name: ibtn.tip

    // The hint belongs to the button for placement but reparents to the
    // window's content item, so no toolbar or dock can paint over it.
    ToolTip {
      anchorItem: ibtn
      text: ibtn.tip
      side: ibtn.tipAbove ? "top" : "bottom"
      open: ima.containsMouse
      // Below the modal, like the window-level hint layer this replaces.
      z: 30
    }
  }

  // A toolbar glyph that can carry the accent without swapping its source in
  // one frame. Icon recolors by resolving a different SVG url, which cannot be
  // interpolated, so the foreground raster stays put and a second, accent-
  // colored raster fades over it. The transition is bound to MotionPolicy like
  // every other Behavior here: off means the accent arrives and leaves at once.
  component AccentIcon: Item {
    id: fade

    property string name: ""
    property bool accent: false
    property int size: 18

    width: fade.size
    height: fade.size

    Icon {
      name: fade.name
      size: fade.size
      anchors.centerIn: parent
      colorKey: "foreground_0"
    }
    Icon {
      name: fade.name
      size: fade.size
      anchors.centerIn: parent
      colorKey: "accent"
      opacity: fade.accent ? 1 : 0
      Behavior on opacity {
        enabled: root.animOn
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }
  }

  // A 1px gap between two groups of buttons. Its size comes from the layout it
  // sits in rather than from the row it divides, so a divider cannot push the
  // row past the window edge when a group gains a button. The side margins
  // are the breathing room around the line; spacing alone puts it too close to
  // the neighbouring glyphs.
  component ToolDivider: Rectangle {
    id: divider

    property bool present: true
    property real presence: divider.present ? 1 : 0

    Layout.preferredWidth: divider.presence
    Layout.minimumWidth: 0
    Layout.preferredHeight: 18
    Layout.leftMargin: (divider.parent === toolbarRow ? 9 : 4) * divider.presence
    Layout.rightMargin: 4 * divider.presence
    Layout.alignment: Qt.AlignVCenter
    visible: divider.presence > 0
    opacity: divider.presence
    color: Ui.tint("foreground_0", 0.13)
    Behavior on presence {
      enabled: root.animOn
      Glide { ms: Ui.normalMs }
    }
  }

  component StatusReading: Row {
    id: reading

    required property string glyph
    required property string value
    property bool separator: true
    property real tone: 0.78
    property real maxTextWidth: Infinity
    // A caller-owned hide (the busy glyph takes this reading's slot);
    // empty values hide regardless.
    property bool show: true

    visible: reading.show && reading.value !== ""
    spacing: 6
    Layout.alignment: Qt.AlignVCenter

    Rectangle {
      anchors.verticalCenter: parent.verticalCenter
      visible: reading.separator
      width: 4
      height: 4
      radius: 2
      color: Ui.tint("foreground_0", 0.28)
    }

    Icon {
      name: reading.glyph
      size: 13
      anchors.verticalCenter: parent.verticalCenter
      opacity: 0.62
    }

    Text {
      anchors.verticalCenter: parent.verticalCenter
      text: reading.value
      color: Ui.tint("foreground_0", reading.tone)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      elide: Text.ElideMiddle
      width: Math.min(implicitWidth, reading.maxTextWidth)
    }
  }

  // Qt loads local asynchronous images on one reader thread. Keep at most
  // one thumbnail in that thread's queue so opening a picture can jump in
  // between previews and recently visible cards can overtake buffered cells.
  property var _pendingThumbnails: []
  property Item _decodingThumbnail: null
  property VideoPreviewQueue videoPreviews: VideoPreviewQueue {
    backend: root.backend
  }
  property Timer thumbnailWatchdog: Timer {
    id: thumbnailWatchdog

    interval: 12000
    onTriggered: {
      const stalled = root._decodingThumbnail
      if (stalled === null) return
      root._decodingThumbnail = null
      // Detach the source so its late Ready cannot paint into a card that has
      // moved on, then let the next queued preview take the slot.
      if (stalled.status !== Image.Ready && stalled.status !== Image.Error)
        stalled._decodeSource = ""
      if (root._pendingThumbnails.length > 0) Qt.callLater(root._startThumbnail)
    }
  }

  function _queueThumbnail(item) {
    root._retireThumbnail(item)
    if (String(item.versionedSource) === "") return
    root._pendingThumbnails.push(item)
    Qt.callLater(root._startThumbnail)
  }

  function _retireThumbnail(item) {
    const index = root._pendingThumbnails.indexOf(item)
    if (index >= 0) root._pendingThumbnails.splice(index, 1)
    if (root._decodingThumbnail !== item) return
    root._decodingThumbnail = null
    thumbnailWatchdog.stop()
    if (root._pendingThumbnails.length > 0) Qt.callLater(root._startThumbnail)
  }

  function _startThumbnail() {
    if (root._destroying || root._decodingThumbnail !== null) return
    const pending = root._pendingThumbnails
    if (pending.length === 0) return
    let next = 0
    for (let i = 1; i < pending.length; i++) {
      if (pending[i].decodePriority < pending[next].decodePriority) next = i
    }
    const item = pending.splice(next, 1)[0]
    root._decodingThumbnail = item
    // One unreadable or stalled source owns the single reader thread until
    // it reports a terminal status. Cap that wait so a bad file cannot freeze
    // every thumbnail behind it.
    thumbnailWatchdog.restart()
    item.startDecode()
  }

  component ThumbnailImage: Image {
    id: thumbnail

    property url requestedSource
    readonly property url versionedSource: root._thumbnailUrl(String(thumbnail.requestedSource))
    property int decodePriority: 0
    property bool fadeIn: false
    // Keep the Qt source stable until this delegate's request owns the slot.
    property url _decodeSource

    // PreserveAspectCrop expands the decode request to cover the sourceSize
    // box. Keep the decode bounded and cover the clipped card at paint time.
    readonly property real coverScale: implicitWidth > 0 && implicitHeight > 0
      ? Math.max(parent.width / implicitWidth, parent.height / implicitHeight) : 0
    anchors.centerIn: parent
    width: implicitWidth * coverScale
    height: implicitHeight * coverScale
    fillMode: Image.Stretch
    asynchronous: true
    cache: true
    source: _decodeSource
    opacity: status === Image.Ready ? 1 : 0
    Behavior on opacity {
      enabled: thumbnail.fadeIn && root.animOn && thumbnail.status === Image.Ready
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    // Photograph thumbnails come from the backend's libvips
    // shrink-on-load decoder (no full-resolution frontend decode, disk
    // cache shared across visits); video posters keep the FFmpeg lane
    // in VideoCardPreview. Any backend failure falls back to the Qt
    // decode below, so a missing backend degrades, never blanks.
    function startDecode() {
      const wanted = String(thumbnail.requestedSource)
      const path = wanted !== "" ? root.pathOf(wanted) : ""
      const backend = root.backend
      if (backend !== null && backend !== undefined && path.startsWith("/")
          && !Meta.isMedia(path) && !Meta.isAudio(path)) {
        // Cards are ~104-200px on screen; the tall sourceSize boxes are
        // cover-crop headroom for Qt's decoder, not display resolution.
        // Cap the backend request at a 512 bucket (still 2×+ the card
        // at DPR 2) — generation cost scales with decoded pixels.
        const edge = Math.min(512, Math.max(thumbnail.sourceSize.width || 0,
                                            thumbnail.sourceSize.height || 0))
        backend.imageThumb(path, edge > 0 ? edge : 512, function(result) {
          if (String(thumbnail.requestedSource) !== wanted) return
          const file = String(result?.path ?? "")
          thumbnail._decodeSource = file !== ""
            ? Paths.toFileUrl(file) : thumbnail.versionedSource
          thumbnail.finishDecode()
        }, function() {
          if (String(thumbnail.requestedSource) !== wanted) return
          thumbnail._decodeSource = thumbnail.versionedSource
          thumbnail.finishDecode()
        })
        return
      }
      thumbnail._decodeSource = thumbnail.versionedSource
      // A pixmap-cache hit can be Ready in this turn.
      thumbnail.finishDecode()
    }

    function finishDecode() {
      if (root._decodingThumbnail === thumbnail
          && (thumbnail.status === Image.Ready || thumbnail.status === Image.Error)) {
        root._retireThumbnail(thumbnail)
      }
    }

    onVersionedSourceChanged: {
      thumbnail._decodeSource = ""
      root._queueThumbnail(thumbnail)
    }
    onStatusChanged: thumbnail.finishDecode()
    Component.onCompleted: root._queueThumbnail(thumbnail)
    Component.onDestruction: root._retireThumbnail(thumbnail)
  }

  component VideoCardPreview: Loader {
    id: cardPreview

    required property string path
    required property bool requested

    readonly property bool ready: item?.status === Image.Ready
    active: Meta.isMedia(cardPreview.path)
    anchors.fill: parent

    sourceComponent: VideoPreview {
      queue: root.videoPreviews
      path: cardPreview.path
      // An audio container has no video frame to decode. Asking the poster
      // queue anyway paid a full ffmpeg start per card that could only fail;
      // the music glyph is the card's preview.
      requested: cardPreview.requested && !Meta.isAudio(cardPreview.path)
      fillMode: Image.PreserveAspectCrop
    }
  }

  component WelcomePreviewCard: Rectangle {
    id: previewCard

    required property real shelfY
    required property bool layoutReady
    readonly property bool sessionActive: root._initialRequestHandled && root.pageShift > 0.5
    readonly property real previewTop: previewCard.shelfY + previewCard.y
    readonly property bool previewVisible: previewCard.layoutReady
      && previewCard.previewTop < welcomePage.contentY + welcomePage.height
      && previewCard.previewTop + previewCard.height > welcomePage.contentY
    // Keep an admitted preview warm as it scrolls offscreen. Hiding the
    // welcome page ends the session and releases every card's image source.
    property bool previewRequested: false
    onPreviewVisibleChanged: {
      if (previewVisible && sessionActive) previewRequested = true
    }
    onSessionActiveChanged: previewRequested = sessionActive && previewVisible
  }

  // A button in the viewer's in-window prompts. Same flat surface as the edit
  // dock's actions, with a danger treatment for actions that destroy work.
  component DialogButton: Rectangle {
    id: db

    property string label: ""
    // Optional leading glyph from the shipped icon set. The welcome actions
    // use it to say what each one opens; the prompts leave it empty and stay
    // the plain text buttons they were. `iconCycle` is the welcome Open
    // button's slidefade: the same fade/travel primitive the launcher uses
    // for its badge strip, on a shorter slot.
    property string icon: ""
    property var iconCycle: []
    property int _iconIndex: 0
    readonly property string _shownIcon: db.iconCycle.length > 0
      ? db.iconCycle[db._iconIndex % db.iconCycle.length] : db.icon
    property bool primary: false
    property bool danger: false

    signal clicked()

    implicitWidth: Math.max(96, dbRow.implicitWidth + 28)
    implicitHeight: 34
    radius: RoundingPolicy.radius
    opacity: db.enabled ? 1 : Ui.disabledOpacity
    Behavior on opacity {
      enabled: root.animOn
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    color: !db.enabled ? Ui.tint("foreground_0", 0.05)
      : db.danger
        ? (dbMa.pressed ? Ui.tint("red", 0.30)
          : (dbMa.containsMouse ? Ui.tint("red", 0.22) : Ui.tint("red", 0.14)))
        : db.primary
          ? (dbMa.pressed ? Ui.tint("accent", 0.34)
            : (dbMa.containsMouse ? Ui.tint("accent", 0.28) : Ui.tint("accent", 0.18)))
          : (dbMa.pressed ? Ui.tint("foreground_0", 0.14)
            : (dbMa.containsMouse ? Ui.tint("foreground_0", 0.10) : "transparent"))
    border.width: 1
    border.color: !db.enabled ? Ui.tint("foreground_0", 0.10)
      : db.danger ? Ui.tint("red", 0.75)
      : db.primary ? Ui.tint("accent", 0.75)
      : Ui.tint("foreground_0", 0.18)

    Behavior on color {
      enabled: root.animOn
      ColorAnimation { duration: Ui.fastMs }
    }

    Timer {
      interval: 1800
      repeat: true
      running: db.iconCycle.length > 1 && db.visible && root.animOn
      onTriggered: db._iconIndex = (db._iconIndex + 1) % db.iconCycle.length
    }

    Row {
      id: dbRow

      anchors.centerIn: parent
      spacing: 7

      // Cycling glyphs use the shared double-buffered slidefade, so the old
      // icon finishes painting while the new one is staged. The single-glyph
      // path below stays the direct SVG load the other dialogs rely on.
      Item {
        anchors.verticalCenter: parent.verticalCenter
        visible: db.iconCycle.length > 1
        width: visible ? 15 : 0
        height: 15

        CrossfadeIcon {
          anchors.centerIn: parent
          name: db._shownIcon
          size: 15
          colorKey: db.danger ? "red" : db.primary ? "accent" : "foreground_0"
          slideX: 5
          durationMs: Ui.fastMs
          animate: root.animOn
          directionFor: glyph => glyph === db.iconCycle[0] ? -1 : 1
        }
      }

      // The shared Icon (theme-aware) rather than a direct asset path:
      // glyph names are theme names here, and several (file-folder)
      // have no shipped file behind them any more.
      Icon {
        anchors.verticalCenter: parent.verticalCenter
        visible: db.icon !== "" && db.iconCycle.length <= 1
        name: db.icon
        size: 15
        colorKey: db.danger ? "red" : db.primary ? "accent" : "foreground_0"
      }

      Text {
        id: dbText

        anchors.verticalCenter: parent.verticalCenter
        text: db.label
        color: db.danger ? Ui.solid("red")
          : db.primary ? Ui.solid("accent") : Ui.solid("foreground_0")
        font.pixelSize: Ui.fontM
        font.family: Ui.fontFamily
        font.weight: db.primary || db.danger ? Font.DemiBold : Font.Normal
      }
    }

    MouseArea {
      id: dbMa

      anchors.fill: parent
      enabled: db.enabled
      hoverEnabled: db.enabled
      cursorShape: Qt.ArrowCursor
      onClicked: db.clicked()
    }

    Accessible.role: Accessible.Button
    Accessible.name: db.label
  }

  // A row in the viewer's context menu. Hover is a hard state change, not a
  // transition: the mixer's and the tray's menus switch their fill on the
  // pointer and nothing eases, so the viewer's rows do the same. The glyph
  // comes from the shipped set under assets/icons, through the same `Icon` the
  // toolbar draws with.
  // ------------------------------------------------------------------- model

  property bool _usingSecondListing: false
  readonly property FolderListModel folderModel: root._usingSecondListing
    ? secondListing : firstListing
  property ViewerFolderModel firstListing: ViewerFolderModel { id: firstListing }
  property ViewerFolderModel secondListing: ViewerFolderModel { id: secondListing }

  component PhotoBackdrop: Item {
    id: ground

    property alias source: image.source
    readonly property alias status: image.status
    readonly property real shrink: Math.max(1, Math.max(width, height) / 256)

    clip: true

    Image {
      id: image

      width: Math.max(1, ground.width / ground.shrink)
      height: Math.max(1, ground.height / ground.shrink)
      anchors.centerIn: parent
      scale: ground.shrink
      sourceSize.width: Math.round(width)
      sourceSize.height: Math.round(height)
      asynchronous: true
      retainWhileLoading: true
      cache: false
      smooth: true
      fillMode: Image.PreserveAspectCrop
      layer.enabled: true
      layer.effect: MultiEffect {
        blurEnabled: true
        blurMax: 96
        blur: 1.0
        autoPaddingEnabled: false
      }
    }

    Rectangle {
      anchors.fill: parent
      visible: image.status === Image.Ready || image.paintedWidth > 0
      color: Ui.tint("background_0", 0.64)
    }
  }

  component ViewerFolderModel: FolderListModel {
    id: listing

    // Keep an idle listing away from the process working directory.
    folder: "file:///dev"
    nameFilters: Meta.nameFilters(true)
    showDirs: false
    sortField: FolderListModel.Name

    onStatusChanged: {
      if (status !== FolderListModel.Ready) return
      if (listing === root.folderModel) root._syncCurrentIndex()
      const request = root._folderRequest
      if (request?.model === listing)
        Qt.callLater(root._settleFolderRequest, request)
    }
    onCountChanged: {
      if (listing === root.folderModel && status === FolderListModel.Ready)
        root._syncCurrentIndex()
      const request = root._folderRequest
      if (request?.model === listing)
        Qt.callLater(root._settleFolderRequest, request)
    }
  }

  // ----------------------------------------------------------------- actions

  // A file url as a filesystem path. QML publishes no `toLocalFile`, so the
  // scheme is cut off and the remainder percent-decoded; a string carrying no
  // scheme is already a path. One function serves `currentPath`, `openFile`'s
  // folder/name split and any caller that needs the path, so those answers
  // cannot disagree about which file is loaded.
  // Whether a dropped url names a format this viewer decodes. Local image
  // paths and file: URLs pass; remote and non-file schemes do not, and the
  // extension table is the same one the folder filter and status dot use.
  function isMediaUrl(url) {
    const s = String(url ?? "")
    if (s === "") return false
    if (s.indexOf("://") >= 0 && !s.startsWith("file:")) return false
    const file = SU.basename(root.pathOf(s))
    return Meta.isMedia(file) || Meta.typeKey(file) !== ""
  }

  function pathOf(fileUrl) {
    const u = String(fileUrl ?? "")
    if (u === "") return ""
    const cut = u.indexOf("://")
    const raw = cut < 0 ? u : u.substring(cut + 3)
    try {
      return decodeURIComponent(raw)
    } catch (err) {
      // A bare "%" in a file name is not a valid escape and decodeURIComponent
      // throws on it; the raw remainder is the path as the url spelled it,
      // which is the honest answer rather than no answer.
      return raw
    }
  }

  // Any input openFile accepts as an encoded file:// URL: a bare absolute path
  // gains its encoding here, a file: URL is normalized through it, and anything
  // else passes through. Storing the normalized form is what keeps a "#" in a
  // file name as "%23" in `currentFile`, which is what `Image.source` loads.
  function _normalizeInput(fileUrl) {
    const u = String(fileUrl ?? "")
    if (u === "") return u
    if (u.indexOf("://") < 0) {
      if (u.startsWith("/")) return Paths.toFileUrl(u)
      return u
    }
    if (u.startsWith("file:")) return Paths.normalizeFileUrl(u)
    return u
  }

  // A user navigation during a paste owns the document now. Stop the write
  // before it can land on the picture the user just opened, and retire its
  // partial temp; the sequence bump makes the late exit a no-op.
  function _abortPaste() {
    if (!root.pasteBusy) return false
    root._pasteSeq++
    root.pasteBusy = false
    if (pasteProc.running) pasteProc.running = false
    if (root._pasteTemp !== "") Exec.rm(root._pasteTemp)
    root._pasteTemp = ""
    return true
  }

  // Drop the temp backing the picture on screen. Called when another file
  // replaces it or the welcome page unloads it, never while a paste is still
  // writing its replacement.
  function _retirePasteSource() {
    if (root._pasteSource === "") return
    Exec.rm(root._pasteSource)
    root._pasteSource = ""
    root._clipboardImageSource = false
  }

  function openFile(fileUrl) {
    // A save owns currentFile until it finishes: it paints from it and then
    // reloads it, so a navigation landing in between would write the wrong
    // picture to the target.
    const normalized = root._normalizeInput(fileUrl)
    const path = root.pathOf(normalized)
    if (root.exportBusy || path === "") return false
    root._abortPicker()
    root._abortPaste()
    root.stopSlideshow()
    root._folderRequest = null
    // A file can arrive from outside while the Save As form is checking its
    // target. The new document replaces the form, and the probe's late answer
    // must not start an export of the new picture to the old path.
    root._abortSaveProbe()
    root.dialogMode = ""
    root.pendingOverwriteTarget = ""
    root.saveError = ""
    root._closeAfterSave = false
    root._homeAfterSave = false
    root._homePending = false
    // The clipboard copy was for the document being replaced; its late answer
    // must not close the window over the newly opened file.
    root._closeAfterCopy = false
    // A file opening while the Home carousel is still running wins: keep the
    // new source and let the transition settle into the viewer side.
    root._cancelHome()
    // Leaving the pasted image for another file retires its temp. Keeping
    // it would leave one copy per paste until the window closes, and the
    // save-as-text rule would still speak for a file the user owns.
    if (root._pasteSource !== "" && root._pasteSource !== path)
      root._retirePasteSource()
    root._clipboardImageSource = root._pasteSource !== ""
      && path === root._pasteSource
    root._resetBlurPlate()
    root.discardEdits()
    // Arm the switch BEFORE the source changes. A cached decode can reach
    // Ready in the same turn as the assignment; arming afterwards would miss
    // the only status change the latch waits for, leaving the fit snap on for
    // the whole fallback window and playing the first fit change as a zoom-in.
    root.resetView()
    root.currentIndex = -1
    root.currentFile = normalized
    root._noteSwitchLanded()
    // The folder is the source's own path, so it is already set when a file in
    // the SAME folder is opened - reopening a neighbour, or a drop. Assigning
    // the identical value is not a change and produces no status transition;
    // claiming the index against the rows already loaded is the whole job
    // here. The model's status handler covers a first load into a new folder.
    //
    // `file:` url, not the bare path: `FolderListModel.folder` takes a url, and
    // handed a plain path it never leaves `Loading` with a count of 0, so
    // Next/Prev walk an empty model and appear dead. Measured on this build
    // against the same directory - `file:///tmp/.../gallery` settles at Ready
    // with 4 rows, the bare path stays Loading with 0.
    const dir = root._folderUrl(SU.parentDir(path))
    if (String(root.folderModel.folder) !== dir) root.folderModel.folder = dir
    root._syncCurrentIndex()
    return true
  }

  function _syncCurrentIndex() {
    const path = root.currentPath
    const model = root.folderModel
    if (path === "" || model.status !== FolderListModel.Ready
      || String(model.folder) !== root._folderUrl(SU.parentDir(path))) {
      root.currentIndex = -1
      return
    }
    const name = SU.basename(path)
    for (let i = 0; i < model.count; i++) {
      if (model.get(i, "fileName") === name) {
        root.currentIndex = i
        return
      }
    }
    root.currentIndex = -1
  }

  function resetView() {
    root._switchSeq++
    root._switchingFile = true
    root.photoFade.stop()
    root.photoReveal = 0
    root._slideFrom = null
    root._snapViewScale = true
    root.fileSnapFallback.restart()
    root.panResetAnim.stop()
    root._zoomAnchored = false
    root.zoomFactor = 1.0
    root.fitToWindow = true
    // A new file has no relationship to the old file's angle: snap to upright
    // instead of spinning the incoming picture back from wherever the previous
    // one was left.
    root._rotationSnap = true
    root.rotationAngle = 0
    Qt.callLater(function() { root._rotationSnap = false })
    root.panX = 0
    root.panY = 0
  }

  // A switch is landed when the incoming source reaches Ready/Error. A cached
  // or same-URL assignment can be Ready before resetView's event turn ends,
  // so one deferred check compares the source it was armed for: an old Ready
  // cannot release a latch meant for the incoming file, while a reopen of the
  // same URL (which emits no status change at all) still clears it.
  function _noteSwitchLanded() {
    if (root.isMedia) {
      root.stopSlideshow()
      root._switchingFile = false
      root._snapViewScale = false
      root.fileSnapFallback.stop()
      root._slideFrom = null
      return
    }
    const seq = root._switchSeq
    const src = String(root.currentFile)
    Qt.callLater(function() {
      if (root._destroying) return
      if (seq !== root._switchSeq || !root._switchingFile) return
      if (String(img.source) !== src) return
      root._settleSwitch(seq)
    })
  }

  function _settleSwitch(seq) {
    if (root._destroying) return
    if (seq !== root._switchSeq || !root._switchingFile) return
    // Backend presentation has no frontend decoder status to settle
    // on: the still image's source is empty by construction, so the
    // source check below deadlocked the latch at photoReveal 0 —
    // tiles painted underneath a permanently invisible stage. The
    // landed edge on this path is TileGrid.ready (tilesWatch).
    if (root._tilesMode) {
      if (!tilesGrid.ready) return
      root._switchingFile = false
      root._snapViewScale = false
      root.fileSnapFallback.stop()
      if (root.animOn) root.photoFade.restart()
      else {
        root.photoReveal = 1
        root._slideFrom = null
      }
      return
    }
    // The latch is armed before the new source is assigned. An immediate
    // metadata answer must not settle against the outgoing picture's Ready.
    if (String(img.source) !== String(root.currentFile)) return
    if (img.status !== Image.Ready && img.status !== Image.Error) return
    // Both layers must describe the same file before the one reveal starts.
    if (img.status === Image.Ready && (String(canvasBackdrop.source) !== String(root.currentFile)
        || (canvasBackdrop.status !== Image.Ready && canvasBackdrop.status !== Image.Error))) return
    root._switchingFile = false
    root._snapViewScale = false
    root.fileSnapFallback.stop()
    if (img.status === Image.Ready && root.animOn) root.photoFade.restart()
    else {
      root.photoReveal = img.status === Image.Ready ? 1 : 0
      root._slideFrom = null
    }
  }

  function loadIndex(i, fromSlide) {
    if (root.annotateSession || root.exportBusy || root.cropActive || root._homeTransition
      || root.hasEdits() || root.folderModel.status !== FolderListModel.Ready
      || root.folderModel.count === 0) return
    root._abortPaste()
    root._folderRequest = null
    const slideFrom = fromSlide === true && root.animOn && slidePicture.status === Image.Ready
      && String(slidePicture.source) === String(root.currentFile)
      ? { source: String(root.currentFile), x: img.x, y: img.y, width: img.width,
          height: img.height, scale: img.scale, rotation: img.rotation } : null
    // A clean edit session follows the next picture. The dock stays open and
    // the empty document is reset, so the same tools are ready on the new
    // image; a session carrying marks keeps the current picture.
    const keepEditing = root.editMode && !root.hasEdits()
    root._resetBlurPlate()
    if (keepEditing) root._clearEditState()
    else root.discardEdits()
    if (i < 0)
      i = root.folderModel.count - 1
    if (i >= root.folderModel.count)
      i = 0
    // The switch latch is armed before the source changes for the same reason
    // openFile does it: a Ready that lands inside the assignment would
    // otherwise be missed and leave the fit snap (and the missing zoom tween)
    // on until the fallback timer fired.
    root.resetView()
    // The folder's frames are user files. The pasted image's temp is not
    // part of this browse and must not stay open behind the new picture.
    root._retirePasteSource()
    root._slideFrom = slideFrom
    root.currentIndex = i
    // The role is "fileUrl", not "fileURL": case matters and get answers
    // undefined on a role it does not know, which would blank the image with no
    // error anywhere.
    root.currentFile = root.folderModel.get(i, "fileUrl")
    root._noteSwitchLanded()
    root._revealStripCurrent()
    if (root.isMedia) root.editMode = false
    else if (keepEditing) root._ensureBlurPlate()
  }

  // The chevrons and keyboard navigation share the same document guard.
  readonly property bool canStepFile: root.hasFile && !root._homeTransition
    && root.folderModel.count > 1 && !root.annotateSession
    && !root.cropActive && !root.exportBusy && !root.hasEdits()

  function nextImage() {
    if (!root.canStepFile) return
    root.loadIndex(root.currentIndex + 1)
  }
  function prevImage() {
    if (!root.canStepFile) return
    root.loadIndex(root.currentIndex < 0 ? -1 : root.currentIndex - 1)
  }

  // The seek lane stays inside the media family. The top-bar chevrons call
  // the unrestricted prevImage/nextImage above, so crossing into an image is
  // still one click away without making the transport jump media kinds.
  function _mediaNeighbour(offset) {
    const i = root.currentIndex + offset
    if (i < 0 || i >= root.folderModel.count) return false
    return Meta.isMedia(String(root.folderModel.get(i, "fileName")))
  }
  function previousMedia() {
    if (!root._mediaNeighbour(-1)) return
    root.prevImage()
  }
  function nextMedia() {
    if (!root._mediaNeighbour(1)) return
    root.nextImage()
  }

  // The sliders are a per-player preference, not window state. Both the
  // toolbar button and the shortcut land here so neither can drift from the
  // other, and a player that never loaded cannot be toggled into a dock it
  // will not draw.
  function toggleVideoAdjustments() {
    const playback = videoPlayback.item
    if (playback === null || playback === undefined || !playback.canAdjust) return
    playback.adjustmentsOpen = !playback.adjustmentsOpen
  }

  // A finished audio track is a queue entry, not a stop: when the immediate
  // neighbour is audio too, open it. A video or image next door stays put; the
  // viewer does not decide to cross media kinds on its own.
  function _advanceAudioAfterEnd() {
    if (!Meta.isAudio(root.currentFileName)) return
    if (root._destroying || root._switchingFile || root._homeTransition
      || root.annotateSession || root.cropActive || root.exportBusy
      || root.dialogMode !== "") return
    if (root.currentIndex < 0 || root.folderModel.status !== FolderListModel.Ready) return
    const next = root.currentIndex + 1
    if (next >= root.folderModel.count) return
    if (!Meta.isAudio(String(root.folderModel.get(next, "fileName")))) return
    root.loadIndex(next)
  }

  // A click on a strip thumbnail is the same switch the arrows make, with the
  // same guard: an edit session carrying marks keeps its picture.
  function selectIndex(i) {
    if (!root.hasFile || root._homeTransition || root.cropActive) return
    if (i < 0 || i >= root.folderModel.count) return
    if (i === root.currentIndex) return
    if (stripSlot.selectionLocked) return
    root.loadIndex(i)
  }

  function toggleStrip() {
    if (root.cropActive) return
    if (root.annotateSession || !root.stripAvailable) return
    root.stripOpen = !root.stripOpen
    root._revealStripCurrent()
  }

  // The contentX that puts row `i` in the middle of the strip. Every cell is
  // the same width and the spacing is uniform, so this is arithmetic rather
  // than a delegate lookup that would force every cell between here and the
  // target to be built.
  function _stripCenterX(i) {
    if (typeof stripView === "undefined" || stripView === null) return 0
    return i * (root.stripCellW + root.stripCellGap) + root.stripCellW / 2
      - stripView.width / 2
  }

  // Keep the row inside its own extent. A horizontal list has no vertical
  // axis, and its contentX can outlive the width it was clamped against when
  // a dock opens or closes; a parked-out-of-range offset paints an empty band
  // with no row left to recover from it.
  function _stripClamp() {
    if (typeof stripView === "undefined" || stripView === null) return
    const maxX = stripView.scrollEnd
    const badX = stripView.contentX < -0.5 || stripView.contentX > maxX + 0.5
    const badY = Math.abs(stripView.contentY) > 0.5
    if (!badX && !badY) return
    if (typeof stripScrollAnim !== "undefined" && stripScrollAnim !== null)
      stripScrollAnim.stop()
    if (badX)
      stripView.contentX = Math.max(0, Math.min(maxX, stripView.contentX))
    if (badY) stripView.contentY = 0
  }

  function _stripScrollTo(x) {
    if (typeof stripView === "undefined" || stripView === null) return
    if (typeof stripScrollAnim === "undefined" || stripScrollAnim === null) return
    const to = Math.max(0, Math.min(stripView.scrollEnd, x))
    stripScrollAnim.stop()
    if (!root.animOn) {
      stripView.contentX = to
      return
    }
    stripScrollAnim.from = stripView.contentX
    stripScrollAnim.to = to
    stripScrollAnim.start()
  }

  // Keep the current frame on screen when the strip opens or the picture
  // moves by keyboard. Deferred one tick so a just-opened strip has its width
  // and its delegates before it is asked to centre a row.
  function _revealStripCurrent() {
    if (!root.stripShown || root.currentIndex < 0) return
    const i = root.currentIndex
    Qt.callLater(function() {
      if (!root.stripShown || root.currentIndex !== i) return
      root._stripScrollTo(root._stripCenterX(i))
    })
  }

  // Reveal placement: the current frame is simply there when the strip
  // appears, with no glide from wherever the last session left the row.
  function _stripSnapToCurrent() {
    if (!root.stripShown || root.currentIndex < 0) return
    const i = root.currentIndex
    Qt.callLater(function() {
      if (!root.stripShown || root.currentIndex !== i) return
      if (typeof stripView === "undefined" || stripView === null) return
      stripView.contentX = Math.max(0,
        Math.min(stripView.scrollEnd, root._stripCenterX(i)))
    })
  }
  onCurrentIndexChanged: root._revealStripCurrent()

  // ---- slideshow ----
  //
  // The timer advances the open folder; a configured folder replaces the
  // model's folder first, so the slideshow is not tied to where the current
  // file happened to be opened from. `slideFolder` empty means "the folder of
  // the file on screen", which needs no listing work at all.
  function startSlideshow() {
    if (root.annotateSession || root.cropActive) return
    // A configured folder is enough on the welcome screen: the model is
    // loaded below and the first frame follows it.
    if (root.folderModel.count === 0 && !root.hasFile
        && root.slideFolder === "") return
    if (root.slideFolder === "" && !root.otherImageAvailable) return
    // A show that starts by discarding marks would be a data loss the user
    // never asked for. Finish or reset the session first.
    if (root.hasEdits()) return
    root.slideOpen = false
    root.slideActive = true
    root._slideBeginFolder()
  }

  function stopSlideshow() {
    root.slideActive = false
    if (root._folderRequest?.slideshow) root._folderRequest = null
  }

  function _slideBeginFolder() {
    const dir = root.slideFolder
    if (dir === "" || dir === root.containingFolder()) {
      if (root._folderRequest?.slideshow) root._folderRequest = null
      return
    }
    root._requestFolder(dir, true)
  }

  function _slideAdvance() {
    if (root.annotateSession || !root.slideActive || root._switchingFile) return
    const count = root.folderModel.count
    if (count <= 1) return
    // A show is the photo lane. A folder may now also hold video and audio;
    // stepping into one would either cut the clip short on the next tick or
    // leave the photo show sitting on a paused player. Skip those rows and
    // wrap to the next still; a folder with no other still simply holds.
    for (let step = 1; step < count; step++) {
      const index = (root.currentIndex + step) % count
      if (Meta.isMedia(String(root.folderModel.get(index, "fileName")))) continue
      root.loadIndex(index, true)
      return
    }
  }

  function chooseSlideFolder() {
    root._openPicker("slideshow", {
      mode: "folder",
      title: "Slideshow Folder",
      path: root.slideFolder !== "" ? root.slideFolder : root._currentDirectory()
    }, function(dir) {
      root.slideFolder = dir
      // Changing the folder of a show that is already running moves the show,
      // not just the next start.
      if (root.slideActive) root._slideBeginFolder()
    })
  }

  function useCurrentFolder() {
    root.slideFolder = ""
    if (root.slideActive) root._slideBeginFolder()
  }

  readonly property string slideFolderLabel: root.slideFolder === ""
    ? "This folder" : SU.basename(root.slideFolder)

  // `px`/`py` are viewport coordinates of the point that must stay put (the
  // wheel's position over the picture). Without a cursor anchor, the picture
  // scales around its own centre at the current pan offset.
  function zoomIn(px, py) { root._zoomStep(1, px, py) }
  function zoomOut(px, py) { root._zoomStep(-1, px, py) }

  function _zoomStep(direction, px, py) {
    // Crop owns the picture's scale until the mode ends. Zooming out would
    // let the frame escape the view it was placed in; every other zoom verb is
    // disabled with it for the same reason.
    if (root.cropActive) return
    // Step from the scale the eye is actually seeing, not from a target that a
    // tween still in flight has not reached: a wheel gesture is a stream of
    // steps, and stepping from an unrealised target is exactly what made the
    // picture look like it zoomed first and corrected towards the cursor after.
    const from = root.viewScale
    // A very large photo can fit below the nominal floor. Clamping to 10%
    // there would make the first "out" step zoom *in*; keep the floor under
    // whatever the current fit is.
    const floor = Math.min(root.zoomMinimum, img.fitScale)
    const target = direction > 0
      ? Math.min(from * root.zoomStep, root.zoomMaximum)
      : Math.max(from / root.zoomStep, floor)
    if (!(target > 0) || Math.abs(target - from) < 0.000001) return
    root.panResetAnim.stop()

    const anchored = Number.isFinite(px) && Number.isFinite(py)
    if (anchored) {
      // Re-anchor on the pointer for every step; moving the mouse during a
      // wheel gesture zooms toward wherever it now is.
      root._beginZoomAnchor(px, py, from)
    } else {
      root._zoomCommit()
    }
    // Seed manual zoom from the displayed fit so only the step changes scale.
    if (root.fitToWindow) root.zoomFactor = from
    root.fitToWindow = false
    root.zoomFactor = target
    if (!root.animOn) root._zoomCommit()
  }

  // A scale that has arrived back at the fit is the opening view again. Put
  // the mode back too, or the next dock resize would stop reflowing the image
  // even though the reset control correctly went quiet.
  function _settleFitMode() {
    if (root._zoomAnchored) return
    if (Math.abs(root.zoomFactor - img.fitScale) > 0.0005) return
    if (Math.abs(root.panX) > 0.5 || Math.abs(root.panY) > 0.5) return
    root.fitToWindow = true
  }

  function zoomActual() {
    if (root.cropActive) return
    root._zoomCommit()
    root.fitToWindow = false
    root.zoomFactor = 1.0
    root.panResetAnim.stop()
    root.panX = 0
    root.panY = 0
    root._settleFitMode()
  }
  function zoomFit() {
    if (root.cropActive) return
    root._zoomCommit()
    root.fitToWindow = true
    root._animatePanToZero()
  }

  // The nearest upright equivalent of the current visual angle. Resetting from
  // 270 goes to 360 (+90), not 0 (-270), so the tween never takes the long way
  // around just because the target was spelled as zero.
  function _uprightAngle() {
    const n = root.rotationNormalized
    if (n === 0) return root.rotationAngle
    const down = root.rotationAngle - n
    const up = down + 360
    return (root.rotationAngle - down <= up - root.rotationAngle) ? down : up
  }

  function resetViewFit() {
    if (!root.hasFile || root.cropActive) return false
    // Media has its own transform: the picture is fitted by VideoOutput and
    // offset by the pan, so the photo path's fitToWindow/rotation would move
    // the chrome but leave the video where it was.
    if (root.isMedia) {
      videoPlayback.item?.resetVideoTransform()
      return true
    }
    root._zoomCommit()
    root.fitToWindow = true
    root._animatePanToZero()
    root.rotationAngle = root._uprightAngle()
    return true
  }

  // A resize changes the fitted scale but does not touch the gesture state.
  // If the picture had been moved or zoomed by hand, put it back into fit;
  // the rotation is content, not a view offset, so leave it where it is.
  function refitAfterResize() {
    if (!root.hasFile || root._switchingFile) return false
    // Crop owns a view that is deliberately one step below the fit, so a
    // resize has to reapply that step against the new fit instead of folding
    // the mode back to a bare fit and eating the user's zoom-out.
    if (root.cropActive) {
      root._snapViewScale = true
      root.fitToWindow = false
      root.panResetAnim.stop()
      root.panX = 0
      root.panY = 0
      // Wait for the layout to publish the new fit. Reading it in the resize
      // handler itself can still see the old viewport for a frame.
      Qt.callLater(function() {
        if (root.cropActive)
          root.zoomFactor = Math.max(0.000001, img.fitScale / root.zoomStep)
        root._snapViewScale = false
      })
      return true
    }
    if (root.fitToWindow && Math.abs(root.panX) <= 0.5
        && Math.abs(root.panY) <= 0.5) return false
    root.fitToWindow = true
    root._animatePanToZero()
    return true
  }

  // A turn always returns to the fitted view. The fit is computed from the
  // animated angle, so the image scales through the quarter-turn instead of
  // overflowing sideways and snapping back at the end. Edit mode already did
  // this by forcing fit; normal viewing now does the same.
  function _rotateBy(delta) {
    root._zoomCommit()
    root.rotationAngle = root.rotationAngle + delta
    root.fitToWindow = true
    root._animatePanToZero()
  }

  function rotateCW() { root._rotateBy(90) }
  function rotateCCW() { root._rotateBy(-90) }

  // One rotation chord across both viewers. The image and video keep their
  // own transform models, but the shortcut has to answer the same key and
  // respect the same disabled states as the visible controls.
  function rotateWithShortcut(direction) {
    if (!root.rotationShortcutAvailable) return false
    if (root.isMedia) {
      videoPlayback.item.rotateVideo(direction)
      return true
    }
    root._rotateBy(direction * 90)
    return true
  }

  // Fullscreen through `visibility` and not through a second flag, because a
  // compositor can also take the window out of fullscreen on its own: an
  // internal flag would then disagree with the window's actual state and the
  // next Escape would try to leave a mode the window is not in. `fullscreen`
  // and `chromePinned` read the same live value, so the bars come back with an
  // exit from any source. Layer shell has no `visibility` at all, which is one
  // of the reasons this is a `Window`.
  function toggleFullscreen() {
    const goingFullscreen = root.win.visibility !== Window.FullScreen
    root.win.visibility = goingFullscreen ? Window.FullScreen : Window.Windowed
  }

  // Prefetch one MediaInfo result per file so the panel can open
  // immediately; the service owns the probe and its supersession.
  function refreshInfo() {
    root.infoService.refresh()
  }

  function toggleInfo() {
    if (!root.hasFile) return false
    root.infoOpen = !root.infoOpen
    return true
  }

  // ---- context menu ----

  // The folder the open file sits in, "" when there is no file to place.
  // `currentPath` is already decoded, so this is the plain directory path a
  // file manager takes as an argument.
  function containingFolder() {
    return SU.parentDir(root.currentPath)
  }

  // Every entry below answers whether it had anything to act on, so a caller
  // can tell a refusal from an action that ran. The menu closes either way: it
  // was opened over a picture and the picture has not changed.
  function openContainingFolder() {
    const dir = root.containingFolder()
    root.closeMenu()
    if (dir === "") return false
    return VbHost.launchDefault(dir, "")
  }

  // The daemon's wallpaper domain owns the theme copy + pointer:
  // VbHost.setWallpaper sends the typed wallpaper set transaction for a file
  // the viewer opened from anywhere.
  function setAsWallpaper() {
    const path = root.currentPath
    root.closeMenu()
    if (path === "") return false
    return VbHost.setWallpaper(path)
  }

  // The path as characters: the entry is a path copy, so it is a `text/plain`
  // offer and pastes into an editor, a shell or a config file as written.
  function copyImagePath() {
    const path = root.currentPath
    root.closeMenu()
    if (path === "") return false
    VbHost.setClipboardText(path)
    return true
  }

  // A successful save puts its own result on the clipboard. The path is what
  // every other app wants from a saved picture; a picture that came in as
  // clipboard bytes has no original path to name, so its bytes go back
  // instead.
  function _copySavedTarget(path) {
    const target = String(path ?? "")
    if (target === "") return false
    if (root._clipboardImageSource) {
      const result = VbHost.copyImageFile(target)
      return result !== null && result !== undefined && result.ok === true
    }
    VbHost.setClipboardText(target)
    return true
  }

  // The picture's bytes as image/png, so Chromium and Electron paste targets
  // accept them too. VbHost transcodes non-PNG formats in process.
  function copyImage() {
    const path = root.currentPath
    const mime = Meta.mimeType(root.currentFileName)
    root.closeMenu()
    if (path === "" || mime === "") return false
    const result = VbHost.copyImageFile(path)
    return result !== null && result !== undefined && result.ok === true
  }

  // One dispatcher for the card: an entry carries an action name, and the row
  // reports which one was clicked, so the markup holds no per-entry branches.
  function runMenuEntry(action) {
    switch (action) {
    case "folder": return root.openContainingFolder()
    case "wallpaper": return root.setAsWallpaper()
    case "path": return root.copyImagePath()
    case "image": return root.copyImage()
    }
    return false
  }

  // No menu over an empty viewer: every entry would have nothing to act on,
  // and a menu of dead rows is worse than no menu.
  function openMenuAt(x, y) {
    if (!root.hasFile || root.hasEdits()) return
    root.menuX = x
    root.menuY = y
    root.menuOpen = true
  }

  function closeMenu() {
    if (!root.menuOpen) return
    root.menuOpen = false
  }

  // ---------------------------------------------------------------- editing

  function toggleEdit() {
    if (root.exportBusy || !root.hasFile) return
    if (root.editMode && root.cropActive) root.cancelCrop()
    root.editMode = !root.editMode
    // The dock changes the viewport width. Re-fit on both edges so the image
    // is placed for the surface it is about to be shown on; the animated
    // dock width and pan reset carry the picture there instead of snapping.
    root.fitToWindow = true
    root._animatePanToZero()
    if (root.editMode) {
      root.closeMenu()
      root.uiHidden = false
      // A slideshow must never skip past a document while it is being marked
      // up. The session is the user's, not the timer's.
      root.stopSlideshow()
      root._ensureBlurPlate()
    } else {
      annotations._finishText(true)
    }
  }

  function setEditTool(tool) {
    const next = String(tool)
    if (AnnotationCatalog.VIEWER_TOOLS.indexOf(next) < 0) return
    // The eraser has nothing to erase until the session has a real mark. The
    // panel disables the tile; this guard closes the keyboard and stored-tool
    // paths to the same rule.
    if (next === "eraser" && !annotations.hasInk) return
    root.editTool = next
    if (next === "blur") root._ensureBlurPlate()
  }

  function setAdjust(key, value) {
    if (root.exportBusy) return
    const v = PhotoAdjust.clamp(key, value)
    if (key === "brightness") root.adjustBrightness = v
    else if (key === "contrast") root.adjustContrast = v
    else if (key === "saturation") root.adjustSaturation = v
  }

  function resetAdjust() {
    root.adjustBrightness = 0
    root.adjustContrast = 0
    root.adjustSaturation = 0
  }

  function rotateEdit(direction) {
    // The crop frame is laid out against the current orientation; the dock
    // dims the orientation row while it is up, and the Alt+arrow shortcut must
    // follow the same rule instead of turning the document under the frame.
    // An export reads the rotation after it starts, so it freezes this too.
    if (root.cropActive || root.exportBusy) return false
    root._rotateBy(direction < 0 ? -90 : 90)
    return true
  }

  function undoEdit() {
    if (root.isMedia) return videoPlayback.item?.undoMarkup() === true
    if (root.exportBusy) return false
    if (root.canUndoCrop) return root.undoLastCrop()
    return annotations.undo()
  }
  function redoEdit() {
    if (root.isMedia) return videoPlayback.item?.redoMarkup() === true
    if (root.exportBusy) return false
    if (root.canRedoCrop) return root.redoLastCrop()
    return annotations.redo()
  }

  function clearEditStrokes() {
    if (root.exportBusy) return false
    return annotations.clear()
  }

  // Leave the session and forget everything it carried. A file change and a
  // successful save both land here; Done deliberately does not, because the
  // unsaved work has to stay available to Save.
  function _clearEditState() {
    root.resetAdjust()
    root.rotationAngle = 0
    root.cropActive = false
    root.cropDraft = null
    root.cropOffsetX = 0
    root.cropOffsetY = 0
    root.cropViewW = 0
    root.cropViewH = 0
    root.cropUndoStack = []
    root.cropRedoStack = []
    root.cropZoomSettle.stop()
    root._cropZoomTransition = false
    annotations.reset()
    // An eraser selection belongs to the document that had marks. The next
    // document starts clean, so falling back to the brush keeps the panel
    // showing a usable tool instead of a disabled one.
    if (root.editTool === "eraser") root.editTool = "brush"
  }

  function discardEdits() {
    root.editMode = false
    root._clearEditState()
  }

  function resetAllEdits() {
    if (root.exportBusy) return
    root.resetAdjust()
    root.rotationAngle = root._uprightAngle()
    root.cropActive = false
    root.cropDraft = null
    root.cropOffsetX = 0
    root.cropOffsetY = 0
    root.cropViewW = 0
    root.cropViewH = 0
    root.cropUndoStack = []
    root.cropRedoStack = []
    root.cropZoomSettle.stop()
    root._cropZoomTransition = false
    annotations.reset()
    // No region references the blur plate once the marks are gone; holding
    // its full-size raster would keep a texture alive for a document with no
    // blurs left. A panel still armed on the blur tool keeps its plate, or
    // the next stroke would ask for a blur whose preview was just discarded.
    if (!root.editMode || root.editTool !== "blur") root._resetBlurPlate()
    // Reset all clears the document the eraser was selected against; leaving
    // its disabled tile active would make the next stroke do nothing.
    if (root.editTool === "eraser") root.editTool = "brush"
    root.fitToWindow = true
    root._animatePanToZero()
  }

  // The overlay normalizes a drag; this is the second check at the commit
  // edge, so a stale or hand-built frame cannot reach the exporter.
  function _cropRect(value) {
    const dw = root.docW()
    const dh = root.docH()
    if (value === null || value === undefined) return null
    const x = Math.max(0, Math.min(dw - 1, Number(value.x) || 0))
    const y = Math.max(0, Math.min(dh - 1, Number(value.y) || 0))
    const w = Math.max(1, Math.min(dw - x, Number(value.w) || 1))
    const h = Math.max(1, Math.min(dh - y, Number(value.h) || 1))
    return { x: x, y: y, w: w, h: h }
  }

  function beginCrop() {
    if (!root.hasFile || root.exportBusy) return false
    root.cropZoomSettle.stop()
    root._cropZoomTransition = false
    if (root.cropActive) return root.applyCrop()
    if (annotations.textActive) annotations._finishText(true)
    // Crop starts from the fitted view, one step back. That leaves the frame
    // and its catch points clear of the picture edge without asking the user
    // to zoom first. Zooming back in is locked until the mode ends.
    root._zoomCommit()
    root.panResetAnim.stop()
    root.panX = 0
    root.panY = 0
    root.fitToWindow = false
    root.zoomFactor = Math.max(0.000001, img.fitScale / root.zoomStep)
    root.cropDraft = root._cropRect({ x: 0, y: 0, w: root.docW(), h: root.docH() })
    root.cropActive = true
    return true
  }

  // A crop changes what "fit" means. The cropped picture starts at the scale
  // the old view was using, so its pixels stay where the eye last saw them,
  // then the fit target pulls it into the viewport. Undo runs the same motion
  // backwards: the restored full document starts at the cropped scale and
  // recedes to its own fit.
  function _animateCropView(fromScale) {
    root.cropZoomSettle.stop()
    root._zoomCommit()
    root._cropZoomTransition = true
    // Write the held scale while fit still owns the binding, then release the
    // fit. The other order briefly exposes the old zoomFactor as the target
    // and can start a one-frame tween toward it.
    root.zoomFactor = fromScale
    root.fitToWindow = false
    root.panX = 0
    root.panY = 0
    root.panResetAnim.stop()
    Qt.callLater(function() {
      if (!root._cropZoomTransition) return
      root.fitToWindow = true
      root.cropZoomSettle.restart()
    })
  }

  function _cropState() {
    return {
      offsetX: root.cropOffsetX,
      offsetY: root.cropOffsetY,
      viewW: root.cropViewW,
      viewH: root.cropViewH,
      doc: annotations.documentSnapshot()
    }
  }

  function _restoreCropState(state) {
    if (state === null || state === undefined) return false
    const fromScale = root.viewScale
    // Freeze the fitted scale BEFORE the document extent changes. Otherwise
    // the fit binding sees the restored dimensions while fitToWindow is still
    // true and starts a second, earlier tween that the real transition then
    // has to reverse. Write zoomFactor first for the same reason as above.
    root.zoomFactor = fromScale
    root.fitToWindow = false
    root.panX = 0
    root.panY = 0
    root.cropOffsetX = state.offsetX
    root.cropOffsetY = state.offsetY
    root.cropViewW = state.viewW
    root.cropViewH = state.viewH
    root.cropActive = false
    root.cropDraft = null
    annotations.restoreDocumentSnapshot(state.doc)
    root._animateCropView(fromScale)
    return true
  }

  function _cropStepReady(stack) {
    if (stack.length === 0) return false
    // New marks after the crop are newer than the crop and undo first. The
    // crop becomes the next step exactly when that newer history is exhausted.
    return annotations.historyIndex === stack[stack.length - 1].annIndex
  }

  readonly property bool canUndoCrop: root._cropStepReady(root.cropUndoStack)
  readonly property bool canRedoCrop: root._cropStepReady(root.cropRedoStack)

  function applyCrop() {
    if (!root.cropActive) return false
    const fromScale = root.viewScale
    const frame = root._cropRect(root.cropDraft)
    root.cropActive = false
    root.cropDraft = null
    if (frame === null) return false
    const full = frame.x <= 0 && frame.y <= 0
      && frame.w >= root.docW() && frame.h >= root.docH()
    if (full) {
      // Applying the whole frame is a no-op crop, but it still leaves crop
      // mode: ease the picture back to its normal fit instead of stranding the
      // one-step-out crop scale.
      root._animateCropView(fromScale)
      return false
    }
    annotations.discardRedo()
    const before = root._cropState()
    root.cropOffsetX += frame.x
    root.cropOffsetY += frame.y
    root.cropViewW = frame.w
    root.cropViewH = frame.h
    annotations.shiftDocument(-frame.x, -frame.y)
    const after = root._cropState()
    root.cropUndoStack = root.cropUndoStack.concat([{
      before: before, after: after, annIndex: annotations.historyIndex
    }])
    root.cropRedoStack = []
    root._animateCropView(fromScale)
    return true
  }

  function undoLastCrop() {
    if (!root.canUndoCrop) return false
    const stack = root.cropUndoStack.slice()
    const step = stack.pop()
    root.cropUndoStack = stack
    root.cropRedoStack = root.cropRedoStack.concat([{
      before: step.before, after: root._cropState(), annIndex: step.annIndex
    }])
    return root._restoreCropState(step.before)
  }

  function redoLastCrop() {
    if (!root.canRedoCrop) return false
    const stack = root.cropRedoStack.slice()
    const step = stack.pop()
    root.cropRedoStack = stack
    root.cropUndoStack = root.cropUndoStack.concat([step])
    return root._restoreCropState(step.after)
  }

  function cancelCrop() {
    if (!root.cropActive) return false
    root.cropActive = false
    root.cropDraft = null
    // The one-step-out scale exists for the crop UI only. Leaving the mode
    // returns to the normal fit, where zoom-in is allowed again.
    root.cropZoomSettle.stop()
    root._cropZoomTransition = false
    root.fitToWindow = true
    root._animatePanToZero()
    return true
  }

  // The document's exported extent: a quarter turn swaps the axes, the same
  // rule the export canvas follows.
  function _exportSize() {
    const swap = root.rotationNormalized % 180 === 90
    const w = root.docW()
    const h = root.docH()
    return {
      w: Math.max(1, Math.round(swap ? h : w)),
      h: Math.max(1, Math.round(swap ? w : h))
    }
  }

  // ---- close protection and dialogs ----

  // A Save As existence probe can still be running when the window close or
  // Escape arrives. Bumping the sequence retires its callback, so a late
  // existence check cannot start an export over a prompt that has already
  // replaced the form.
  function _abortSaveProbe() {
    root._saveCheckBusy = false
    root._saveProbeSeq++
  }

  // The one accepted close path. The facade's public close verb re-enters the
  // prompt when it still has edits; this is reached only after that guard has
  // accepted, so it hides without asking again.
  function requestClose() {
    if (root._destroying) return false
    if (root.exportBusy) {
      root._closeAfterSave = true
      return false
    }
    // The export has finished but the clipboard process is still publishing
    // the document. Answer the close once that half lands, exactly as the
    // export half does; prompting now could save over a copy in flight.
    if (root.copyBusy) {
      root._closeAfterCopy = true
      return false
    }
    // A live crop frame is a draft that has not entered the document yet.
    // Closing must not silently discard it just because no mark or grade has
    // been committed; the same three-way prompt owns that decision.
    if (!root.hasEdits() && !root.cropActive) {
      root._closeWindowNow()
      return true
    }
    root._requestClosePrompt()
    return false
  }

  function _closeWindowNow() {
    // Closing an annotation session without a save is a cancel, not an
    // unfinished flow. The service drops the temp and rolls lastPath back.
    if (root.annotateSession) root._finishAnnotation("")
    root._abortPicker()
    root._abortSaveProbe()
    root._cancelHome()
    root.stopSlideshow()
    root._folderRequest = null
    root._folderSession = false
    root.dialogMode = ""
    root._closeAfterSave = false
    root._homeAfterSave = false
    root._homePending = false
    root._closeAfterCopy = false
    // The accepted close path exits the app; there is no facade
    // holding a hidden window behind the shell any more.
    if (root.controller !== null && root.controller !== undefined
        && typeof root.controller.requestQuit === "function")
      root.controller.requestQuit()
    else
      win.visible = false
  }

  function _requestClosePrompt() {
    if (root._destroying) return
    root._abortSaveProbe()
    root.pendingOverwriteTarget = ""
    root.saveError = ""
    root._closeAfterSave = false
    root._homeAfterSave = false
    root._homePending = false
    root.dialogMode = "close"
  }

  // Home returns to the welcome page without closing the viewer. Unsaved marks
  // take the same three-way prompt as a window close; only the landing place
  // of Save and Discard differs.
  function requestHome() {
    if (!root.hasFile || root.exportBusy || root.copyBusy || root._destroying
        || root.annotateSession || root.cropActive || root._homeTransition) return false
    root._abortSaveProbe()
    root.pendingOverwriteTarget = ""
    root.saveError = ""
    root._closeAfterSave = false
    root._homeAfterSave = false
    if (!root.hasEdits()) {
      root._goHomeNow()
      return true
    }
    root._homePending = true
    root.dialogMode = "close"
    return true
  }

  function _goHomeNow() {
    if (root._destroying || root._homeTransition) return
    root.homeShift = 0
    root._homeTransition = true
    root._abortPicker()
    root._homePending = false
    root._homeAfterSave = false
    root._closeAfterSave = false
    root._closeAfterCopy = false
    root.dialogMode = ""
    root.stopSlideshow()
    root.slideOpen = false
    root.closeMenu()
    // discardEdits also leaves the dock and clears the marks and adjustments.
    root.discardEdits()
    root._resetBlurPlate()
    // Preserve the Info toggle for the next file.
    root.stripOpen = false
    root._switchSeq++
    root.fileSnapFallback.stop()
    root._switchingFile = false
    root._snapViewScale = false
    root._zoomAnchored = false
    root.fitToWindow = true
    root.zoomFactor = 1
    root.panX = 0
    root.panY = 0
    root._rotationSnap = true
    root.rotationAngle = 0
    Qt.callLater(function() { root._rotationSnap = false })
    // A folder picked just before Home must not reopen a file behind the
    // welcome page when its model finally reports Ready.
    root._folderRequest = null
    if (root.animOn) root.homeFade.start()
    else root._finishHome()
  }

  function _cancelHome() {
    root.homeFade.stop()
    root._homeTransition = false
  }

  function _finishHome() {
    if (root._destroying || !root._homeTransition) return
    root.homeFade.stop()
    root._folderSession = false
    // The next picture is first seen from the welcome: wait for its decode
    // before letting a saved-open rail draw over it.
    root._awaitInfoFrame = true
    root.currentIndex = -1
    root.currentFile = ""
    root._homeTransition = false
    root._retirePasteSource()
  }

  function _promptDiscard() {
    if (root._homePending) {
      root._homePending = false
      root._goHomeNow()
      return
    }
    root._closeAfterSave = false
    root._closeWindowNow()
  }

  function _cancelDialog() {
    if (root.dialogMode === "") return
    const reopen = root._closeAfterSave || root._homeAfterSave
    root._closeAfterSave = false
    if (root._homeAfterSave) {
      root._homeAfterSave = false
      root._homePending = true
    } else if (!reopen) {
      root._homePending = false
    }
    root._abortSaveProbe()
    root.pendingOverwriteTarget = ""
    root.saveError = ""
    // Cancelling the save/overwrite that the prompt started returns to that
    // prompt instead of silently leaving the user with a dirty window.
    root.dialogMode = reopen ? "close" : ""
  }

  function _promptSaveAndClose() {
    // Closing is not a crop commit. Retire the draft first so the save verbs
    // below are not refused by the crop gate and the window cannot get stuck
    // behind a frame the user has already chosen to leave.
    if (root.cropActive) root.cancelCrop()
    // A text tool still composing is document state too: commit it before the
    // close path exports, or the saved file would omit the line on screen.
    if (annotations.textActive) annotations._finishText(true)
    const home = root._homePending
    if (!root.hasEdits()) {
      if (home) root._goHomeNow()
      else root._closeWindowNow()
      return
    }
    root._closeAfterSave = !home
    root._homeAfterSave = home
    root._homePending = false
    root.dialogMode = ""
    // The annotation contract never overwrites a directly opened source: a
    // reserved capture target writes there, and a direct open offers Save As.
    if (root.annotateSession) {
      if (root.annotateSavePath !== "") {
        if (root._startExport(root.annotateSavePath)) return true
        root._saveStartFailed()
        return false
      }
      return root.openSaveDialog()
    }
    if (root.currentPath === "" || /\.svgz?$/i.test(root.currentPath))
      return root.openSaveDialog()
    return root.requestOverwrite(root.currentPath)
  }

  function requestOverwrite(target) {
    const dest = String(target ?? "")
    if (dest === "") return false
    root.pendingOverwriteTarget = dest
    root.dialogMode = "overwrite"
    return true
  }

  function _confirmOverwrite() {
    if (root.copyBusy) return false
    const target = root.pendingOverwriteTarget
    root.pendingOverwriteTarget = ""
    root.dialogMode = ""
    if (root._startExport(target, true)) return true
    root._saveStartFailed()
    return false
  }

  function _saveStartFailed() {
    const closeAfter = root._closeAfterSave
    const homeAfter = root._homeAfterSave
    root._closeAfterSave = false
    root._homeAfterSave = false
    if (closeAfter) {
      root.dialogMode = "close"
      return
    }
    if (homeAfter) {
      root._homePending = true
      root.dialogMode = "close"
      return
    }
    root.saveError = "Could not start the save."
    root.dialogMode = "save"
  }

  function _normalizeSaveFolder(value) {
    let folder = String(value ?? "").trim()
    if (folder === "~") folder = Paths.home
    else if (folder.startsWith("~/")) folder = Paths.home + folder.substring(1)
    if (!folder.startsWith("/")) return ""
    return folder.length > 1 ? folder.replace(/\/+$/, "") : "/"
  }

  function _probeSaveTarget(path) {
    const seq = ++root._saveProbeSeq
    root._saveCheckBusy = true
    root.saveError = ""
    const info = VbHost.statPath(path)
    if (seq !== root._saveProbeSeq || root._destroying) return
    root._saveCheckBusy = false
    if (!info || info.ok !== true) {
      root.saveError = "Could not check the target."
      return
    }
    root.dialogMode = ""
    if (info.exists === true) {
      root.requestOverwrite(path)
      return
    }
    if (!root._startExport(path)) root._saveStartFailed()
  }

  function _submitSaveDialog() {
    if (root._saveCheckBusy || root.exportBusy || root.copyBusy) return false
    const folder = root._normalizeSaveFolder(root.saveFolder)
    if (folder === "") {
      root.saveError = "Folder must be an absolute path."
      return false
    }
    const name = String(root.saveName ?? "").trim()
    if (name === "" || name === "." || name === ".." || name.indexOf("/") >= 0) {
      root.saveError = "Enter a file name without a folder."
      return false
    }
    const path = folder.replace(/\/$/, "") + "/"
      + ShotLib.ensureImageSuffix(name, "png")
    root.saveError = ""
    root._probeSaveTarget(path)
    return true
  }

  function saveEdited() {
    if (root.cropActive || root.exportBusy || root.copyBusy || !root.hasFile) return false
    // Ctrl+S can arrive while the text tool is still composing. Commit it
    // first, or the exported image would omit the text on screen.
    if (annotations.textActive) annotations._finishText(true)
    if (!root.hasEdits()) return false
    // A deferred capture reserved this path; the service owns the flow and
    // expects this exact file, so Save writes it without an overwrite prompt.
    if (root.annotateSession && root.annotateSavePath !== "")
      return root._startExport(root.annotateSavePath)
    // A directly opened screenshot has no reserved target. Save As is the
    // contract, and the source is never overwritten in place.
    if (root.annotateSession) return root.openSaveDialog()
    // A vector has no raster pixels to write back over itself; Save offers a
    // PNG target instead of turning the.svg file into a mislabeled raster.
    if (/\.svgz?$/i.test(root.currentPath)) return root.openSaveDialog()
    // Saving over the open image is an overwrite, even when it is the obvious
    // target. Nothing writes to an existing file without this confirmation.
    return root.requestOverwrite(root.currentPath)
  }

  function openSaveDialog() {
    if (root.cropActive || root.exportBusy || root.copyBusy || !root.hasFile) return false
    if (annotations.textActive) annotations._finishText(true)
    if (!root.hasEdits()) return false
    const path = root.currentPath
    const dir = SU.parentDir(path)
    const folder = dir !== "" ? dir : Paths.screenshotsDir
    const base = SU.basename(path).replace(/\.[^.]+$/, "")
    root.saveFolder = folder
    root.saveName = base + "-edited.png"
    root.saveError = ""
    root.dialogMode = "save"
    Qt.callLater(function() {
      if (root.dialogMode !== "save") return
      saveFolderInput.text = root.saveFolder
      saveNameInput.text = root.saveName
      saveNameInput.forceActiveFocus()
    })
    return true
  }

  // Export execution (composition, grading, encoding, clipboard copy)
  // lives in MediaPlayerExporter + the native backend; this file keeps
  // only the prompt/close settlement around its finished edge.
  function _startExport(target, overwrite) {
    if (!root.hasFile) return false
    return root.exporter.startExport(String(target ?? ""), overwrite === true)
  }

  // Copy the edited picture, not the source: the exporter composes to a
  // temp PNG, then VbHost.copyImageFile offers the bytes. The edit session
  // survives.
  function copyEdited() {
    if (root.cropActive || root.copyBusy || root.exportBusy || !root.hasFile
        || root._destroying) return false
    if (!root.exporter.startCopy()) {
      Exec.notify("Media Player", "Could not copy the edited image", {
        app: "Media Player", replaceId: 7, timeoutMs: 3000
      })
      return false
    }
    return true
  }

  // The close request that arrived while a copy export was running is still
  // owed an answer once the clipboard half lands (or fails). A successful
  // publish can close; a failed one leaves unsaved work and takes the prompt.
  function _settleCopyClose(ok) {
    if (!root._closeAfterCopy) return false
    root._closeAfterCopy = false
    if (ok) root._closeWindowNow()
    else root._requestClosePrompt()
    return true
  }

  // The exporter's clipboard half landed (or failed): notify, then
  // settle a close that arrived while the copy owned the document.
  function _copyFinished(ok, path) {
    if (ok) {
      Exec.notify("Image copied", "Edited image copied to clipboard", {
        app: "Media Player", replaceId: 7, timeoutMs: 2500
      })
      root._settleCopyClose(true)
      return
    }
    Exec.notify("Media Player", "Could not copy the edited image", {
      app: "Media Player", replaceId: 7, timeoutMs: 3000
    })
    root._settleCopyClose(false)
  }

  function _exportFinished(ok, target, isCopy, errorCode) {
    if (root._destroying) return
    const closeAfter = root._closeAfterSave
    root._closeAfterSave = false
    const homeAfter = root._homeAfterSave
    root._homeAfterSave = false
    if (!ok) {
      Exec.notify("Media Player", isCopy
        ? "Could not copy the edited image"
        : errorCode === "plate-unavailable"
          ? "Could not save: blur layer unavailable"
          : "Could not save the edited image", {
        app: "Media Player", replaceId: 7, timeoutMs: 3000
      })
      if (isCopy) {
        if (closeAfter) root._requestClosePrompt()
        return
      }
      if (closeAfter) root._requestClosePrompt()
      else if (homeAfter) {
        root._homePending = true
        root.dialogMode = "close"
      }
      return
    }
    if (isCopy) return // the clipboard half reports through _copyFinished
    root._invalidateThumbnail(target)
    // A save hands its result to the clipboard as well: the path for a file,
    // the PNG bytes when the picture arrived as binary clipboard data.
    root._copySavedTarget(target)
    Exec.notify("Image saved", target, {
      app: "Media Player", replaceId: 7, timeoutMs: 2500
    })
    root.discardEdits()
    // A screenshot handoff is complete with its save: answer the flow, then
    // close the viewer that hosted it.
    if (root.annotateSession) {
      const annotated = String(target ?? "")
      root._finishAnnotation(annotated)
      root._closeWindowNow()
      return
    }
    if (homeAfter) {
      root._goHomeNow()
      return
    }
    // Drop the source first: a save in place writes the same URL, and an
    // Image whose source string did not change is not re-decoded.
    root.currentFile = ""
    root.openFile(Paths.toFileUrl(target))
    if (closeAfter) root._closeWindowNow()
  }

  // ------------------------------------------------------------------ window

  // The window, held rather than declared as this file's root object. See the
  // note above the root object for why the holder is not decoration.
  property Window win: Window {
    // Map once the Loader publishes the complete window, and unmap as soon
    // as the facade closes it.
    visible: root._appVisible

    // `Window.screen` is a QtQuick Screen and `Ui.primaryScreen` is a
    // host one, so the two cannot be assigned across: binding the latter
    // straight in logs "Unable to assign... to QQuickScreenInfo" and
    // leaves the window on whichever output Qt picked. `_screenFor`
    // is the name-matching bridge on the holder.
    // VbContext.surfaceContext.screen is null in production; an injected
    // screen override redirects screen-attachment assertions in component
    // tests while leaving the ordinary Ui.primaryScreen path untouched.
    screen: root._screenFor(VbContext.surfaceContext && VbContext.surfaceContext.screen
      ? VbContext.surfaceContext.screen : Ui.primaryScreen)

    // Not "transparent": this surface IS the window, so its own color is the
    // ground the gradient below is drawn over and a transparent toplevel is a
    // hole with a title bar over it.
    color: Ui.solid("background_0")

    // A constant, NOT the opened file's name. The compositor's attention rules
    // (`default/hypr/window-rules.lua`) match an unanchored, case-insensitive
    // `error|delete|quit|permission|alert|warning|attention|save` against a
    // window's title and answer `dim_around` - the whole monitor dims. A title
    // built from the path therefore dims the entire screen for a photo called
    // `delete-me.png`. The in-window chrome names the file where it belongs.
    title: "Media Player"

    width: root.baseW
    height: root.baseH
    // A floor rather than a starting size: below this the right-aligned toolbar
    // cluster and the status bar's two groups do not fit, and a window that
    // clips its own controls is worse than a small one.
    minimumWidth: root.minW
    minimumHeight: root.minH

    // Keyboard focus is the compositor's to give and this file's to use. The
    // source claims it with `keyHandler.forceActiveFocus` from a
    // Component.onCompleted, which reaches the key handler only because an
    // ApplicationWindow is visible from its first construction. Here `visible`
    // is the facade's flag, so this window is unmapped when the object is built
    // and a forceActiveFocus then is a request recorded against a surface that
    // does not hold focus. One turn after the map is the earliest point at
    // which it can land.
    // The deferred claims re-check the live surface state when they run,
    // the same pattern LyricsFullscreenOverlay uses. The schedule-time guards
    // below only avoid scheduling obvious misses; only the lambda's own re-check
    // knows whether the window is still mapped/active when the claim actually
    // lands, so a claim queued before a teardown cannot fire on the next holder.
    // A compositor or the user can resize the surface at any time. Refit a
    // picture that has been panned or zoomed so the window keeps showing the
    // whole image; a picture already in fit mode follows the new size itself.
    onWidthChanged: root.refitAfterResize()
    onHeightChanged: root.refitAfterResize()
    onVisibleChanged: {
      if (!visible) return
      Qt.callLater(function() { if (visible) requestActivate() })
      if (!root.hasFile) root.refreshClipboard()
    }
    onActiveChanged: {
      if (!active) return
      Qt.callLater(function() {
        if (active && root._appVisible) keyHandler.forceActiveFocus()
      })
      if (!root.hasFile) root.refreshClipboard()
    }

    // A close that arrives from outside this file goes back through the facade.
    //
    // A dispatcher, `killactive`, a window rule or `SUPER + Q` call
    // `QQuickWindow::close`, which writes `visible` from C++ and so REMOVES
    // the binding above rather than re-evaluating it. Measured on this machine
    // with a window that really maps: after `close`, flipping the bound
    // property false and back true leaves `visible` at false. Left alone, the
    // facade keeps reporting `visible: true` with nothing on screen and
    // `show`'s `if (root.visible) return true` answers without doing anything,
    // so the app cannot be reopened until the shell reloads.
    //
    // Handing the close to the facade's own verb is what recovers it: the verb
    // sets the facade's `visible` false, which hides this window through the
    // normal path, arms `closeSettle`, and tears the controller down. The next
    // open builds a fresh holder, and a fresh holder's binding is evaluated at
    // construction, so it maps.
    //
    // A close with unsaved document state is refused and answered with the
    // in-window Save/Discard prompt. The event is always ignored in favour of
    // the facade verb, even on the clean path: letting Qt close the surface
    // itself would leave the facade believing the viewer is still open, and the
    // next `present` would focus a window that no longer exists.
    //
    // The compositor's close is ignored so the facade and the window's guard
    // stay the only close path: Qt writing `visible` directly would remove the
    // binding above and leave the facade believing the window is still open.
    // `requestClose` reaches the same save prompt as the public verb and
    // hides through `hide` once the document is safe to leave.
    onClosing: function(close) {
      close.accepted = false
      root.requestClose()
    }

    // The content item. Every child below sits in it, so the window's size is
    // the root of every anchor chain.
    //
    // `font.family` is stated on each label rather than once here because Qt 6's
    // `Item` publishes no `font` group - there is nowhere on a content item to
    // put one, and neither does `Window` carry it - so a single inherited
    // assignment does not exist. That is also what every other `Text` in the
    // tree does.
    Item {
      id: content

      anchors.fill: parent

      // subtle ambient gradient behind everything
      Rectangle {
        anchors.fill: parent
        gradient: Gradient {
          GradientStop { position: 0.0; color: Ui.solid("background_1") }
          GradientStop { position: 1.0; color: Ui.solid("background_0") }
        }
      }

      // The pointer's edge proximity is the reveal signal for the auto-hide
      // bars. It is a passive HoverHandler, not a MouseArea: the image's pan
      // surface and the annotation surface keep every press, drag and click.
      HoverHandler {
        id: chromeHover

        onPointChanged: {
          if (!hovered) return
          const dockLeft = content.width - root.rightDockWidth
          const overPicture = point.position.x > root.infoDockWidth
            && point.position.x < dockLeft
          const overEditDock = point.position.x >= dockLeft
          root.hoverNearTop = point.position.y
            <= (overEditDock ? root.editTopReveal : root.topBarH)
          // The strip is summoned from the toolbar itself, not from the
          // strip-height band below it. That band lies over the picture's top,
          // and treating it as chrome made the top of a fitted image
          // unreachable.
          root.hoverNearStrip = overPicture && point.position.y < root.topBarH
          // The edit dock owns the bottom-right corner while it is open. Its
          // footer sits at the window's bottom edge when the status bar is
          // hidden, and revealing that bar from a press on Done/Reset-all
          // would move the buttons out from under the pointer. Reaching the
          // bottom edge of the picture still reveals the bar.
          root.hoverNearBottom = point.position.x < dockLeft
            && point.position.y >= content.height - root.edgeRevealBottom
        }
        onHoveredChanged: {
          if (hovered) return
          root.hoverNearTop = false
          root.hoverNearStrip = false
          root.hoverNearBottom = false
        }
      }

      // ---- blur plate ----
      //
      // The plate is decoded at `blurPlateW/H`, blurred on the GPU and grabbed
      // once into a PNG. Both the on-screen region layer and the export canvas
      // read that file, so the preview and the saved pixels cannot diverge.
      // The host sits behind the gradient: it needs to render for the grab, but
      // never belongs on screen.
      Timer {
        id: blurPlateTimer

        interval: 150
        repeat: false
        onTriggered: root._grabBlurPlate()
      }

      Item {
        id: blurPlateHost

        anchors.fill: parent
        z: -1

        Image {
          id: blurSource

          width: root.blurPlateW
          height: root.blurPlateH
          source: root._blurNeeded && !root._blurPlateDone
            && (root.editMode || root.exporter.blurWaiting)
            ? (root._tilesMode ? root._plateThumbUrl : root.currentFile) : ""
          sourceSize.width: root.blurPlateW
          sourceSize.height: root.blurPlateH
          fillMode: Image.Stretch
          smooth: true
          visible: false

          onStatusChanged: {
            if (status === Image.Ready) root._ensureBlurPlate()
          }
          onSourceSizeChanged: {
            if (status === Image.Ready) root._ensureBlurPlate()
          }
        }

        MultiEffect {
          id: blurPlate

          width: root.blurPlateW
          height: root.blurPlateH
          visible: (root.editMode || root.exporter.blurWaiting)
            && !root._blurPlateDone
          source: blurSource
          blurEnabled: true
          blurMax: 96
          blur: 1.0
        }
      }

      // ---- image viewport ----
      Item {
        id: viewport

        anchors.fill: parent
        // The bars overlay the picture so they can slide away without
        // re-fitting it. The two side docks reserve layout width: MediaInfo on
        // the left and the edit tools on the right. The image re-fits against
        // the width those docks are heading for, so opening Edit moves the
        // frame in the same frame as the dock starts sliding instead of after
        // its tween.
        anchors.leftMargin: root.infoDockWidth
        anchors.rightMargin: root.editDockWidth
        clip: true

        Rectangle {
          anchors.fill: parent
          color: Ui.solid("background_0")
        }

        PhotoBackdrop {
          id: canvasBackdrop

          anchors.fill: parent
          // Backend presentation: no frontend decode of the source at
          // all — the blurred backdrop would otherwise attempt a
          // full-size Qt decode of the very file the tiles exist to
          // avoid decoding (and log its allocation failure). The
          // tiles' own preview covers the stage meanwhile.
          source: root.hasFile && !root.isMedia && !root._tilesMode ? root.currentFile : ""
          opacity: (1 - root.pageShift) * root.photoOpacity
          onStatusChanged: {
            if (root._switchingFile && (status === Image.Ready || status === Image.Error))
              root._noteSwitchLanded()
          }
        }

        // Vector probe at natural size. The main view below rasterizes vectors
        // at display size (see `vecRaster`); the probe is what reports the
        // intrinsic size that computation needs, because the main view's own
        // `sourceSize` is the raster size once set and not the natural
        // one. Gated on `isVector` so raster photos never pay for a second
        // decode. Invisible but still loads: visibility gates painting, not
        // loading (measured).
        Image {
          id: vectorProbe

          visible: false
          source: root.isVector ? root.currentFile : ""
          asynchronous: true
          cache: false
        }

        Loader {
          id: videoPlayback

          anchors.fill: parent
          // The player lives in the same fitted viewport as a photo: the top
          // bar overlays the picture unless chrome is pinned, and pinning
          // reserves the band through `fitTop` on the same clock as the photo
          // stage. Reading the bar's live y here instead made the video shrink
          // every time an auto-hidden toolbar slid in over it.
          anchors.topMargin: root.fitTop
          z: 1
          active: root.isMedia && !root._homeTransition && win.visible
          // The player pulls in QtMultimedia and its whole transport tree;
          // compile it off-thread so the first video open does not block the
          // window on the type loader.
          asynchronous: true
          source: Qt.resolvedUrl("VideoPlayback.qml")

          onActiveChanged: {
            if (!active) {
              Qt.callLater(function() {
                if (!videoPlayback.active) vbMediaPlayer?.reclaimMemory()
              })
            }
          }

          onLoaded: {
            item.source = Qt.binding(() => root.currentFile)
            item.previewPath = Qt.binding(() => root.currentPath)
            item.previewQueue = root.videoPreviews
            item.backend = Qt.binding(() => root.backend)
            item.adjustmentDockHost = content
            item.adjustmentTopInset = Qt.binding(() => root.toolbarInset)
            item.playbackOrigin = Qt.binding(() => Qt.point(
              viewport.x + videoPlayback.x, viewport.y + videoPlayback.y))
            item.chromeAllowed = Qt.binding(() => root.chromeAllowed)
            item.autoHideControls = Qt.binding(() => !root.chromePinned)
            item.fullscreen = Qt.binding(() => root.fullscreen)
            item.canStepPrevious = Qt.binding(() => root.hasFile && !root._homeTransition
              && root._mediaNeighbour(-1))
            item.canStepNext = Qt.binding(() => root.hasFile && !root._homeTransition
              && root._mediaNeighbour(1))
            item.trimPickerBusy = Qt.binding(() => root.pickBusy
              && root._pickerKind === "video-trim")
          }
        }

        Connections {
          target: videoPlayback.item
          function onTrimRequested(startMs, endMs) {
            root.chooseVideoTrimTarget(startMs, endMs)
          }
          function onPreviousRequested() { root.previousMedia() }
          function onNextRequested() { root.nextMedia() }
          function onFullscreenRequested() { root.toggleFullscreen() }
          function onPlaybackEnded() { root._advanceAudioAfterEnd() }
        }

        Text {
          anchors.centerIn: parent
          z: 2
          visible: videoPlayback.status === Loader.Error
          text: "Media playback requires Qt Multimedia"
          color: Ui.solid("red")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
        }

        Item {
          id: imageStage

          visible: !root.isMedia

          anchors.fill: parent
          // Above the backdrop but below the welcome page.
          z: 1
          // Home is a cross-fade, not a slide: the stage (picture, ink and all)
          // fades out where it stands while the welcome fades in over it.
          // homeShift already animates, so the opacity is free of a second
          // clock, and neither page moves under the pointer.
          opacity: 1 - root.pageShift
          // The layer is the grade's only cost: with every slider at rest
          // the image is drawn directly, and an active grade re-renders the
          // image and its ink into one texture. MultiEffect's brightness,
          // contrast and saturation are GPU uniforms, so a drag updates the
          // picture without a decode or a canvas repaint.
          layer.enabled: root.editAdjusted
          layer.effect: MultiEffect {
            brightness: root.adjustBrightness
            contrast: root.adjustContrast
            saturation: root.adjustSaturation
            autoPaddingEnabled: false
          }

          // The transform host for both decoders. Still photos use a plain
          // Image, whose async reader leaves the GUI thread free; only a
          // format that can actually animate uses AnimatedImage, whose loader
          // holds that thread for a full-size raster even when asynchronous.
          // Keeping the transform here gives both decoders the same fit, zoom,
          // pan, fade and rotation chain, and the idle child carries an empty
          // source.
          Item {
            id: img

            // The `status` property below publishes the standard
            // statusChanged signal, which is what the file-switch latch and
            // the deferred settle listen for.
            readonly property var activeImage: root.isAnimated ? animatedImage : staticImage
            // Guard the proxies: a binding can be evaluated while the child
            // items are still being built, when neither id is addressable yet.
            readonly property url source: activeImage ? activeImage.source : ""
            readonly property int status: activeImage ? activeImage.status : Image.Null
            readonly property size sourceSize: activeImage
              ? activeImage.sourceSize : Qt.size(0, 0)
            readonly property real paintedWidth: activeImage ? activeImage.paintedWidth : 0
            readonly property real paintedHeight: activeImage ? activeImage.paintedHeight : 0
            // The full source extent, independent of the visible crop. The
            // decoder children keep this size and are shifted by the crop
            // origin; the transform host itself is the cropped viewport.
            // Painted extent, not sourceSize, is the reliable raster answer:
            // a sourceSize that has not landed yet is 0 even while the decoder
            // already paints the frame, and using it here collapsed the whole
            // host (and its shadow) to one pixel.
            readonly property real sourceW: root._tilesMode
              ? Math.max(1, Number(root._imageInfo.width ?? 1))
              : root.isVector
              ? (vectorProbe.implicitWidth > 0 ? vectorProbe.implicitWidth : 1)
              : (sourceSize.width > 0 ? sourceSize.width
                : (paintedWidth > 0 ? paintedWidth : 1))
            readonly property real sourceH: root._tilesMode
              ? Math.max(1, Number(root._imageInfo.height ?? 1))
              : root.isVector
              ? (vectorProbe.implicitHeight > 0 ? vectorProbe.implicitHeight : 1)
              : (sourceSize.height > 0 ? sourceSize.height
                : (paintedHeight > 0 ? paintedHeight : 1))
            readonly property real viewW: root.cropApplied
              ? Math.max(1, Math.min(root.cropViewW, sourceW))
              : (root.isVector ? sourceW : (paintedWidth > 0 ? paintedWidth : sourceW))
            readonly property real viewH: root.cropApplied
              ? Math.max(1, Math.min(root.cropViewH, sourceH))
              : (root.isVector ? sourceH : (paintedHeight > 0 ? paintedHeight : sourceH))

            width: img.viewW
            height: img.viewH
            // The decoders clip themselves below; this host stays unclipped so
            // the crop handles can paint over the picture's edge.
            clip: false
            // The anchor-locked pan of a wheel zoom: derived from the live
            // scale, so the point under the pointer stays fixed for the whole
            // tween. An idle view uses the committed pan. The rotation is
            // undone and reapplied around the picture's centre, which is what
            // makes the relation hold at any angle.
            readonly property real anchorCos: Math.cos(root.rotationAnim * Math.PI / 180)
            readonly property real anchorSin: Math.sin(root.rotationAnim * Math.PI / 180)
            function anchorPanX(scale) {
              return root._zoomAnchorX - viewport.width / 2
                - scale * (root._zoomLocalX * img.anchorCos - root._zoomLocalY * img.anchorSin)
            }
            function anchorPanY(scale) {
              return root._zoomAnchorY - img.fitCenterY
                - scale * (root._zoomLocalX * img.anchorSin + root._zoomLocalY * img.anchorCos)
            }
            readonly property real panLiveX: root._zoomAnchored
              ? img.anchorPanX(root.viewScale) : root.panX
            // The fit centre is not the viewport centre when the chrome takes
            // a band off the top and bottom: the picture is centred in the
            // free area, and the zoom anchor is measured from that same centre.
            readonly property real fitFreeH: Math.max(1,
              viewport.height - root.fitTop - root.fitBottom)
            readonly property real fitW: Math.max(1,
              viewport.width - 2 * root.fitPad)
            readonly property real fitH: Math.max(1,
              fitFreeH - 2 * root.fitPad)
            // The picture is centred in the uncovered area, not in the padded
            // one: subtracting the pad from the height must not lift it.
            readonly property real fitCenterY: root.fitTop + fitFreeH / 2
            readonly property real panLiveY: root._zoomAnchored
              ? img.anchorPanY(root.viewScale) : root.panY
            rotation: root.rotationAnim
            scale: root.viewScale
            x: viewport.width / 2 - width / 2 + img.panLiveX
            y: img.fitCenterY - height / 2 + img.panLiveY
            // The compositor follows the same reveal for the photo and its
            // backdrop. A vector keeps painted pixels during re-rasterization.
            readonly property bool hasPixels: root._tilesMode
              ? tilesGrid.ready
              : status === Image.Ready || (root.isVector && paintedWidth > 0)
            opacity: root.photoOpacity

            // The scale that fits, measured against the ROTATED painted
            // extent: a 90 or 270 degree turn swaps which source dimension
            // is the horizontal one, and fitting against the unrotated pair
            // is what made a portrait shot overflow the window sideways
            // after a rotation. paintedWidth/Height (not sourceSize) are
            // the inputs: sourceSize is the decode size and collapses on
            // every re-decode (rotation and zoom steps re-decode with
            // cache:false), which fed the collapse back through width and
            // oscillated the viewport until the decode landed. The painted
            // extent is the compositor's own landed answer, so the fit
            // holds still across the decode gap. The chain stays acyclic:
            // width feeds painted, painted feeds fitScale, fitScale feeds
            // scale, and nothing feeds back into width.
            //
            // Vectors do not use the painted extent: their raster IS the
            // `vecRaster` size below, so fitting against painted would fit
            // the raster against itself and always answer ~1. They fit
            // against the probe's intrinsic extent instead (`vecFit`), which
            // is also what `zoomIn`/`zoomOut` step off (they read this very
            // property) and what the status bar prints.
            // Device pixels per logical one for this window (same mechanism
            // as ClipboardPreview's preview pane): the raster is sized in
            // device pixels and the item in logical ones, so without this a
            // scale=2 output would show a logical-sized raster scaled up by
            // the compositor.
            readonly property real vecDpr: Window.window ? Window.window.devicePixelRatio : 1

            // The vector fit, measured against the probe's rotated footprint
            // for the same reason the raster fit uses the animated painted
            // one. Using only the target 90/270 axes would let a vector's
            // corners leave the viewport during the turn, because the
            // footprint is widest at 45 degrees. Falls back to 1.0 while the
            // probe has not landed; the raster below stays `undefined` until
            // then, so the fallback only steadies the scale for a frame,
            // never a decode.
            readonly property real vecFit: {
              const vw = root.cropApplied ? width : vectorProbe.implicitWidth
              const vh = root.cropApplied ? height : vectorProbe.implicitHeight
              const a = root.rotationAnim * Math.PI / 180
              const c = Math.abs(Math.cos(a))
              const s = Math.abs(Math.sin(a))
              const ew = vw * c + vh * s
              const eh = vw * s + vh * c
              if (!(ew > 0) || !(eh > 0) || viewport.width <= 0 || img.fitH <= 0)
                return 1.0
              return Math.min(img.fitW / ew, img.fitH / eh)
            }

            // The vector scale in effect: the animated view scale, so a
            // vector rasterises at the size it is actually drawn at during a
            // zoom or fit transition.
            readonly property real vecEff: root.viewScale

            // The vector raster size in device pixels: the logical display
            // extent (`width`/`height` times the effective scale) times the
            // DPR, bucketed. Both sides scale by the ONE long-side factor so
            // the request stays exactly proportional to the intrinsic aspect:
            // rounding each side independently would ask for a different
            // aspect, and unlike raster photos (which fit a mismatched
            // request within, preserving aspect) vectors stretch to exactly
            // the requested size (measured). (0, 0) while the probe has not
            // landed, which keeps `sourceSize` at `undefined` (natural) for
            // that first frame instead of rasterizing a 1x1 fallback.
            readonly property size vecRaster: {
              if (!root.isVector) return Qt.size(0, 0)
              const vw = vectorProbe.implicitWidth
              const vh = vectorProbe.implicitHeight
              if (!(vw > 0) || !(vh > 0)) return Qt.size(0, 0)
              const dw = vw * vecEff * vecDpr
              const dh = vh * vecEff * vecDpr
              const need = Math.max(dw, dh)
              if (!(need > 0)) return Qt.size(0, 0)
              const k = Meta.bucketLong(need) / need
              return Qt.size(Math.max(1, Math.round(dw * k)), Math.max(1, Math.round(dh * k)))
            }

            readonly property real fitScale: {
              if (root.isVector) return vecFit
              const iw = (root.cropApplied || root._tilesMode) ? width : paintedWidth
              const ih = (root.cropApplied || root._tilesMode) ? height : paintedHeight
              if (iw <= 0 || ih <= 0 || viewport.width <= 0 || img.fitH <= 0)
                return 1.0
              // Fit the rotated footprint, not the unrotated box. During a
              // quarter-turn tween the footprint is widest at 45 degrees; using
              // the target's swapped axes alone would let the corners run out
              // of the viewport until the animation landed.
              const a = root.rotationAnim * Math.PI / 180
              const c = Math.abs(Math.cos(a))
              const s = Math.abs(Math.sin(a))
              const bw = iw * c + ih * s
              const bh = iw * s + ih * c
              if (!(bw > 0) || !(bh > 0)) return 1.0
              return Math.min(img.fitW / bw, img.fitH / bh)
            }

            // Only the picture is clipped to the cropped view. The crop
            // overlay is a sibling of this clip, not a child of it, so a
            // handle centred on the edge is not cut in half.
            Item {
              anchors.fill: parent
              clip: true
              opacity: annotations.compositedPhotoReady ? 0 : 1

            // Large photographs: backend-decoded tiles in source
            // coordinates, shifted by the crop origin exactly like the
            // still decoder below. Invisible (and unrequested) on the
            // ordinary path.
            MediaPlayerTileGrid {
              id: tilesGrid

              visible: root._tilesMode
              x: -root.cropOffsetX
              y: -root.cropOffsetY
              width: root._tilesMode ? img.sourceW : 0
              height: root._tilesMode ? img.sourceH : 0
              backend: root.backend
              path: root.currentPath
              sourceW: root._tilesMode ? img.sourceW : 0
              sourceH: root._tilesMode ? img.sourceH : 0
              viewScale: root.viewScale
              viewRotation: root.rotationAnim
              viewportItem: viewport
            }

            // Still photos: the common case, and the one that must never hold
            // the shell while it decodes.
            Image {
              id: staticImage

              x: -root.cropOffsetX
              y: -root.cropOffsetY
              // Raster photos keep their natural implicit size; vectors need
              // the intrinsic probe size because their raster can be larger.
              width: root.isVector ? img.sourceW : implicitWidth
              height: root.isVector ? img.sourceH : implicitHeight
              source: root.isMedia || root.isAnimated || root._tilesMode
                || root._imageInfoPending ? "" : root.currentFile
              // Vectors rasterize larger than the item (see `vecRaster`), so
              // they map the raster onto the item rect: Pad draws the raster
              // unscaled, which shows a blown-up central crop. Raster photos
              // decode at their natural size, which already matches the item,
              // so both modes paint them identically.
              fillMode: root.isVector ? Image.PreserveAspectFit : Image.Pad
              asynchronous: true
              smooth: true
              // Uncached: switching files must not retain a full-resolution
              // pixmap for every previous picture in the shared cache.
              cache: false
              // Keep the landed frame while a vector re-rasterizes underneath;
              // scoped to vectors so raster switches keep their blank-then-
              // paint handoff.
              retainWhileLoading: root.isVector
              sourceSize: root.isVector && vecRaster.width > 0 ? vecRaster : undefined
            }

            // Animated files only. Its loader blocks the GUI thread for a
            // full-size raster even with `asynchronous: true` (measured), which
            // is exactly the shell-wide freeze a photo must not cause.
            AnimatedImage {
              id: animatedImage

              x: -root.cropOffsetX
              y: -root.cropOffsetY
              width: root.isVector ? img.sourceW : implicitWidth
              height: root.isVector ? img.sourceH : implicitHeight
              source: root.isAnimated ? root.currentFile : ""
              fillMode: root.isVector ? Image.PreserveAspectFit : Image.Pad
              asynchronous: true
              smooth: true
              cache: false
              retainWhileLoading: root.isVector
              sourceSize: root.isVector && vecRaster.width > 0 ? vecRaster : undefined
              // Gated on the window being mapped as well as on the application
              // being active: an animated image must stop decoding when the
              // viewer is closed, not for as long as the shell is active.
              playing: root.win.visible && Qt.application.state === Qt.ApplicationActive
            }
            }

          }

          // Warm a bounded copy of the current slide while it is on screen.
          // Its transform and source stay fixed throughout the next reveal.
          Item {
            id: slideCrossfade

            anchors.fill: parent
            // The incoming-file branch stays empty in backend
            // presentation: warming it would frontend-decode the very
            // source the tiles path exists to avoid. The outgoing
            // slide above still crossfades from its captured source.
            readonly property url warmSource: root._slideFrom !== null ? root._slideFrom.source
              : (!root._tilesMode && root.slideActive && root.animOn && !root.isMedia
                ? root.currentFile : "")
            opacity: root._slideFrom !== null ? 1 - root.photoReveal : 0
            visible: opacity > 0

            Rectangle {
              anchors.fill: parent
              color: Ui.solid("background_0")
            }

            PhotoBackdrop {
              anchors.fill: parent
              source: slideCrossfade.warmSource
            }

            RectangularShadow {
              x: slidePicture.x
              y: slidePicture.y
              width: slidePicture.width
              height: slidePicture.height
              rotation: slidePicture.rotation
              scale: slidePicture.scale
              color: "#a0000000"
              blur: 32
            }

            Image {
              id: slidePicture

              source: slideCrossfade.warmSource
              x: root._slideFrom?.x ?? img.x
              y: root._slideFrom?.y ?? img.y
              width: root._slideFrom?.width ?? img.width
              height: root._slideFrom?.height ?? img.height
              scale: root._slideFrom?.scale ?? img.scale
              rotation: root._slideFrom?.rotation ?? img.rotation
              sourceSize: Qt.size(1920, 1920)
              asynchronous: true
              cache: false
              fillMode: Image.PreserveAspectFit
              smooth: true
            }
          }

          // The annotation surface sits above the picture and derives its
          // own display geometry from the image's transforms, so zoom, pan
          // and rotation need no second mapping. Only edit mode gives it a
          // tool; with no tool the pan area keeps the pointer.
          MediaPlayerAnnotations {
            id: annotations

            visible: root.editMode && root.hasFile
            docWidth: Math.max(1, img.width)
            docHeight: Math.max(1, img.height)
            centerX: img.x + img.width / 2
            centerY: img.y + img.height / 2
            viewScale: root.viewScale
            imageRotation: root.rotationAnim
            docOffsetX: root.cropOffsetX
            docOffsetY: root.cropOffsetY
            photoSource: root.currentFile
            photoWidth: img.sourceW
            photoHeight: img.sourceH
            blurPlateSource: root.blurPlateUrl
            blurPlateK: root.blurPlateK
            tool: root.editMode ? root.editTool : ""
            ink: root.editInk
            penWidth: root.editPenWidth
            fontSize: root.editFontSize
            // A crop frame owns the pointer while it is being drawn; the ink
            // surface comes back on Apply, with every stroke intact.
            interactive: root.editMode && !root.exportBusy && !root.cropActive
              && root.editTool !== "pan"
            onHistoryCommitted: root.cropRedoStack = []
            onZoomStepped: function(direction, anchorX, anchorY) {
              if (direction > 0) root.zoomIn(anchorX, anchorY)
              else root.zoomOut(anchorX, anchorY)
            }
          }

          // Crop sits above the ink, not inside the picture. Its dim plates
          // must cover annotations outside the frame too, and its handles must
          // not be clipped by the image viewport. The layer mirrors the
          // image's transform so the frame still moves, turns and zooms with
          // the document.
          Item {
            id: cropLayer

            x: img.x
            y: img.y
            width: img.width
            height: img.height
            rotation: img.rotation
            scale: img.scale
            visible: root.cropActive

            MediaPlayerCropOverlay {
              anchors.fill: parent
              viewScale: root.viewScale
              cropActive: root.cropActive
              frame: root.cropActive ? root.cropDraft : null
              onFrameEdited: function(frame) { root.cropDraft = frame }
            }
          }
        }

        // The picture's own shadow, outside imageStage so an active photo grade
        // does not tint it. Geometry mirrors the image's transform, including
        // the live rotation and zoom, so the plate stays under the picture
        // through every gesture instead of being baked into its texture.
        RectangularShadow {
          x: img.x
          y: img.y
          width: Math.max(1, img.width)
          height: Math.max(1, img.height)
          rotation: img.rotation
          scale: img.scale
          visible: root.hasFile && !root._switchingFile
            && (img.status === Image.Ready || (root._tilesMode && tilesGrid.ready)
              || (root.isVector && img.paintedWidth > 0))
          opacity: (1 - root.pageShift) * root.photoOpacity
          color: "#a0000000"
          blur: 32
          // Between the backdrop and the picture: a negative z put it behind
          // the backdrop, which is opaque enough to hide the shadow entirely.
          z: 0
        }

        // Welcome, with the recent shelf. The artwork was a placeholder for a
        // page that had nothing to say about what this window is for; the
        // files it opened last say it better, and the shelf is also the
        // fastest way back into one.
        Flickable {
          id: welcomePage

          // The welcome fades in place over the fading picture. It is a
          // Flickable so a short window can still reach the folder shelf
          // instead of clipping it at the bottom; when the content fits there
          // is nothing to scroll.
          x: 0
          y: 0
          width: parent.width
          height: parent.height
          contentWidth: width
          contentHeight: Math.max(height, welcome.height + 32)
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          interactive: contentHeight > height
          opacity: root.pageShift
          visible: !root.hasFile || root._homeTransition
          enabled: !root.hasFile
          z: 2

          Column {
            id: welcome

            property bool positioned: false
            onPositioningComplete: positioned = true

            x: (parent.width - width) / 2
            y: Math.max(16, (parent.height - height) / 2)
            width: Math.min(parent.width - root.welcomeGutter, root.welcomeMaxW)
            spacing: 14

          // A clipboard can change while this screen is already up. Recheck
          // when the pointer reaches the actions rather than polling the clipboard
          // on a timer; moving toward Paste is exactly the moment its state
          // needs to be current.
          HoverHandler {
            onHoveredChanged: {
              if (hovered && !root.hasFile) root.refreshClipboard()
            }
          }

          Column {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 4

            Text {
              anchors.horizontalCenter: parent.horizontalCenter
              text: "Drop an image, video or audio file here"
              color: Ui.solid("foreground_0")
              font.pixelSize: 18
              font.family: Ui.fontFamily
              font.weight: Font.DemiBold
            }
            Text {
              anchors.horizontalCenter: parent.horizontalCenter
              text: "or open one from your file manager"
              color: Ui.tint("foreground_0", 0.56)
              font.pixelSize: Ui.fontM
              font.family: Ui.fontFamily
            }
          }

          Row {
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 8

            DialogButton {
              label: "Open"
              icon: "image"
              iconCycle: ["image", "file-video", "file-music"]
              enabled: !root.pickBusy
              onClicked: root.openImagePicker()
            }
            DialogButton {
              label: "Open folder"
              icon: "file-folder"
              enabled: !root.pickBusy
              onClicked: root.openFolderPicker()
            }
            DialogButton {
              label: "Paste"
              icon: "clipboard"
              enabled: root.canPasteClipboard
              onClicked: root.pasteClipboard()
            }
          }

          Column {
            id: recentShelf

            property bool positioned: false
            onPositioningComplete: positioned = true
            width: parent.width
            spacing: 8
            visible: root.recentFiles.length > 0

            // The heading is a section rule, the way the menu's grouped
            // results are: the label ends where the hairline begins and the
            // line runs to the shelf's right edge.
            RowLayout {
              width: parent.width
              spacing: 8

              Text {
                Layout.alignment: Qt.AlignVCenter
                text: "RECENT MEDIA"
                color: Ui.tint("foreground_0", 0.45)
                font.pixelSize: Ui.fontS
                font.family: Ui.fontFamily
                font.weight: Font.DemiBold
                font.letterSpacing: 1.2
              }

              Divider {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                color: Ui.tint("foreground_0", 0.14)
              }
            }

            Grid {
              id: recentGrid

              property bool positioned: false
              onPositioningComplete: positioned = true
              anchors.horizontalCenter: parent.horizontalCenter
              columns: Math.min(4, Math.max(1, root.recentFiles.length))
              rowSpacing: root.welcomeCardGap
              columnSpacing: root.welcomeCardGap

              Repeater {
                model: root.recentModel

                delegate: WelcomePreviewCard {
                  id: recentCard

                  required property string path

                  shelfY: welcome.y + recentShelf.y + recentGrid.y
                  layoutReady: welcome.positioned && recentShelf.positioned && recentGrid.positioned
                  readonly property int cols: Math.min(4, root.recentFiles.length)
                  width: Math.min(root.welcomeCardW,
                    Math.floor((welcome.width - (cols - 1) * root.welcomeCardGap) / cols))
                  height: 104
                  radius: RoundingPolicy.radius
                  // The preview fills the whole card now; the fill is only
                  // the ground behind a transparent picture.
                  color: Ui.tint("background_2", 0.90)
                  border.width: 1
                  border.color: Ui.tint("foreground_0",
                    recentMa.containsMouse ? 0.30 : 0.12)
                  clip: true

                  // A Rectangle's clip is its bounding box, not its rounded
                  // path. One mask over the picture and its name bar keeps
                  // both inside the card's corners; a square theme has
                  // nothing to mask and skips the offscreen pass.
                  Item {
                    id: recentContent

                    anchors.fill: parent
                    clip: true
                    layer.enabled: recentCard.previewVisible && RoundingPolicy.radius > 0
                    layer.smooth: true
                    layer.effect: MultiEffect {
                      maskEnabled: true
                      maskSource: recentMask
                      maskThresholdMin: 0.5
                      maskSpreadAtMin: 0.5
                    }

                    ThumbnailImage {
                      requestedSource: recentCard.previewRequested && !Meta.isMedia(recentCard.path)
                        ? Paths.toFileUrl(recentCard.path) : ""
                      decodePriority: recentCard.previewVisible ? 0 : 2
                      fadeIn: true
                      // Allow extra vertical detail for the center crop of
                      // portraits while bounding the decoded raster.
                      sourceSize.width: 320
                      sourceSize.height: 960
                    }

                    VideoCardPreview {
                      id: recentVideo
                      path: recentCard.path
                      requested: recentCard.previewRequested
                    }

                    Icon {
                      anchors.centerIn: parent
                      visible: recentVideo.active && !recentVideo.ready
                      name: Meta.isAudio(recentCard.path) ? "music" : "play"
                      size: 28
                    }

                    // Hover is a tint on the picture, kept above it but below
                    // the name bar so the label stays legible.
                    Rectangle {
                      anchors.fill: parent
                      anchors.bottomMargin: 22
                      color: Ui.tint("foreground_0", 0.10)
                      opacity: recentMa.containsMouse ? 1 : 0
                      Behavior on opacity {
                        enabled: root.animOn
                        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                      }
                    }

                    // One full-width strip at the foot carries the name. The
                    // picture runs to the card edge behind it, so the shelf
                    // uses the whole card instead of a separate caption row.
                    Rectangle {
                      anchors.left: parent.left
                      anchors.right: parent.right
                      anchors.bottom: parent.bottom
                      height: 22
                      color: Ui.tint("background_0", 0.66)
                      bottomLeftRadius: recentContent.layer.enabled ? 0 : recentCard.radius
                      bottomRightRadius: bottomLeftRadius

                      Text {
                        anchors.fill: parent
                        anchors.leftMargin: 6
                        anchors.rightMargin: 6
                        text: SU.basename(recentCard.path)
                        color: Ui.tint("foreground_0", 0.92)
                        font.pixelSize: Ui.fontS
                        font.family: Ui.fontFamily
                        elide: Text.ElideMiddle
                        horizontalAlignment: Text.AlignHCenter
                        verticalAlignment: Text.AlignVCenter
                      }
                    }
                  }

                  // The shape the content is masked to: the card's own
                  // corners, painted opaque for the mask to read and never
                  // drawn itself. Its layer keeps the texture available.
                  Rectangle {
                    id: recentMask

                    anchors.fill: parent
                    radius: RoundingPolicy.radius
                    color: "#000000"
                    visible: false
                    layer.enabled: recentContent.layer.enabled
                    layer.smooth: true
                  }

                  // The card's border sits above the full-bleed picture, so
                  // the frame still reads at the edge.
                  Rectangle {
                    anchors.fill: parent
                    radius: RoundingPolicy.radius
                    color: "transparent"
                    border.width: recentCard.border.width
                    border.color: recentCard.border.color
                  }

                  MouseArea {
                    id: recentMa

                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.ArrowCursor
                    onClicked: {
                      root.openPath(recentCard.path)
                    }
                  }

                }
              }
            }
          }

          Column {
            id: folderShelf

            property bool positioned: false
            onPositioningComplete: positioned = true
            width: parent.width
            spacing: 8
            visible: root.recentFolders.length > 0

            RowLayout {
              width: parent.width
              spacing: 8

              Text {
                Layout.alignment: Qt.AlignVCenter
                text: "RECENT FOLDERS"
                color: Ui.tint("foreground_0", 0.45)
                font.pixelSize: Ui.fontS
                font.family: Ui.fontFamily
                font.weight: Font.DemiBold
                font.letterSpacing: 1.2
              }

              Divider {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                color: Ui.tint("foreground_0", 0.14)
              }
            }

            // Folders are the same card as the pictures above them, not a
            // row of chips: a shelf that mixes both should read as one shelf.
            // The previews run to the card edge, and the name rides the same
            // translucent foot as a recent picture.
            Grid {
              id: folderGrid

              property bool positioned: false
              onPositioningComplete: positioned = true
              anchors.horizontalCenter: parent.horizontalCenter
              columns: Math.min(4, Math.max(1, root.recentFolders.length))
              rowSpacing: root.welcomeCardGap
              columnSpacing: root.welcomeCardGap

              Repeater {
                model: root.recentFolderModel

                delegate: WelcomePreviewCard {
                  id: folderCard

                  required property string path

                  shelfY: welcome.y + folderShelf.y + folderGrid.y
                  layoutReady: welcome.positioned && folderShelf.positioned && folderGrid.positioned
                  readonly property int cols: Math.min(4, root.recentFolders.length)
                  width: Math.min(root.welcomeCardW,
                    Math.floor((welcome.width - (cols - 1) * root.welcomeCardGap) / cols))
                  height: 104
                  radius: RoundingPolicy.radius
                  border.width: 1
                  border.color: Ui.tint("foreground_0",
                    folderMa.containsMouse ? 0.24 : 0.12)

                  Rectangle {
                    id: folderPlate

                    anchors.fill: parent
                    // Full-bleed, like the picture cards: the plate is the
                    // card, so its corners follow the same rounding.
                    radius: RoundingPolicy.radius
                    color: Ui.tint("background_2", 0.90)
                    clip: true

                    // A folder is a place, not a file: its tile spreads the
                    // first pictures inside it across the plate, leaning east
                    // like a hand of prints. The listing is read only while
                    // the welcome owns the screen, so a shelf of folders
                    // cannot hold decoders while a picture is being viewed.
                    FolderListModel {
                      id: folderPreview

                      folder: folderCard.previewRequested
                        ? Paths.toFileUrl(folderCard.path) : ""
                      nameFilters: Meta.nameFilters()
                      showDirs: false
                      sortField: FolderListModel.Name

                      function updatePreviewPaths() {
                        if (folderCard.previewRequested && status !== FolderListModel.Ready) return
                        const paths = []
                        if (folderCard.previewRequested) {
                          const previewCount = Math.min(5, folderPreview.count)
                          for (let i = 0; i < previewCount; i++) {
                            paths.push(String(folderPreview.get(i, "fileUrl")))
                          }
                        }
                        root._syncPreviewPaths(folderPreviewPaths, paths)
                      }

                      onFolderChanged: Qt.callLater(updatePreviewPaths)
                      onStatusChanged: Qt.callLater(updatePreviewPaths)
                      onCountChanged: Qt.callLater(updatePreviewPaths)
                      onDataChanged: Qt.callLater(updatePreviewPaths)
                    }

                    ListModel { id: folderPreviewPaths }

                    readonly property int previewCount: folderPreviewPaths.count
                    // A shear keeps the strips full height and lets adjacent
                    // sheets share the same slanted edge: the fan tiles the
                    // plate instead of leaving the corner wedges a rotation
                    // would. `previewSlant` is the overhang the end strips
                    // need so the plate is covered at both edges.
                    readonly property real previewSlant:
                      Math.round(height * Math.tan(18 * Math.PI / 180))
                    readonly property real previewFanW: width + 2 * previewSlant

                    Item {
                      id: folderPlateContent

                      anchors.fill: parent
                      clip: true
                      // The fan is not layered: this layer rasterizes its
                      // sheared slice geometry with 4x MSAA, so the diagonal
                      // cuts are smooth. The same pass masks the full-bleed
                      // previews back to the plate's rounded corners, which
                      // Rectangle.clip alone cannot follow.
                      layer.enabled: folderCard.previewVisible
                        && folderPlate.previewCount > 0
                      layer.smooth: true
                      layer.samples: 4
                      layer.effect: MultiEffect {
                        maskEnabled: folderPlate.radius > 0
                        maskSource: folderPlateMask
                        maskThresholdMin: 0.5
                        maskSpreadAtMin: 0.5
                      }

                      Item {
                        id: previewFan

                        x: -folderPlate.previewSlant
                        y: 0
                        width: folderPlate.previewFanW
                        height: folderPlate.height
                        visible: folderPlate.previewCount > 0
                        // East, like a handful of prints spread in a hand.
                        transform: Shear { xAngle: -18 }

                        Repeater {
                          model: folderPreviewPaths

                          delegate: Rectangle {
                            id: previewSlice

                            required property int index
                            required property string path

                            // Equal shares of the full-size fan: two pictures
                            // split the plate in two, five split it in five.
                            width: previewFan.width / folderPlate.previewCount
                            height: previewFan.height
                            x: previewSlice.index * width
                            color: Ui.solid("background_2")
                            border.width: 1
                            border.color: Ui.tint("background_0", 0.60)
                            antialiasing: true
                            clip: true

                            ThumbnailImage {
                              requestedSource: folderCard.previewRequested ? previewSlice.path : ""
                              decodePriority: folderCard.previewVisible ? 1 : 2
                              sourceSize.width: 160
                              sourceSize.height: 480
                            }
                          }
                        }
                      }

                      // A folder without a readable picture still needs a
                      // folder mark rather than an empty plate.
                      Icon {
                        anchors.centerIn: parent
                        visible: folderPlate.previewCount === 0
                        name: "file-folder"
                        // Proportional to the card, so a narrow welcome
                        // shrinks the glyph with the plate instead of leaving
                        // a full-size folder in a small tile.
                        size: Math.round(folderCard.width * 0.23)
                        colorKey: "foreground_0"
                        opacity: 0.62
                      }

                      // Hover tint above the previews, below the name foot,
                      // matching the picture card.
                      Rectangle {
                        anchors.fill: parent
                        anchors.bottomMargin: 22
                        color: Ui.tint("foreground_0", 0.10)
                        topLeftRadius: folderPlateContent.layer.enabled ? 0 : folderPlate.radius
                        topRightRadius: topLeftRadius
                        opacity: folderMa.containsMouse ? 1 : 0
                        Behavior on opacity {
                          enabled: root.animOn
                          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                        }
                      }

                      // One full-width strip at the foot, exactly like a
                      // recent picture's name bar; the previews show through
                      // behind it.
                      Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 22
                        color: Ui.tint("background_0", 0.66)
                        bottomLeftRadius: folderPlateContent.layer.enabled ? 0 : folderPlate.radius
                        bottomRightRadius: bottomLeftRadius

                        Text {
                          anchors.fill: parent
                          anchors.leftMargin: 6
                          anchors.rightMargin: 6
                          text: SU.basename(folderCard.path) || folderCard.path
                          color: Ui.tint("foreground_0", 0.92)
                          font.pixelSize: Ui.fontS
                          font.family: Ui.fontFamily
                          elide: Text.ElideMiddle
                          horizontalAlignment: Text.AlignHCenter
                          verticalAlignment: Text.AlignVCenter
                        }
                      }
                    }

                    // The plate's rounded path, read only by the content
                    // layer's mask above. Never painted itself.
                    Rectangle {
                      id: folderPlateMask

                      anchors.fill: parent
                      radius: folderPlate.radius
                      color: "#000000"
                      visible: false
                      layer.enabled: folderPlateContent.layer.enabled && folderPlate.radius > 0
                      layer.smooth: true
                    }
                  }

                  // The card's own border is behind the full-bleed plate, so
                  // repeat it above the previews to keep the frame.
                  Rectangle {
                    anchors.fill: parent
                    radius: RoundingPolicy.radius
                    color: "transparent"
                    border.width: folderCard.border.width
                    border.color: folderCard.border.color
                    antialiasing: true
                  }

                  MouseArea {
                    id: folderMa

                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.ArrowCursor
                    onClicked: root.openFolder(folderCard.path)
                  }
                }
              }
            }
          }
          }
        }

        Text {
          anchors.centerIn: parent
          // The frontend decoder's Error, unless the backend took over
          // this file (then a TileGrid failure is the error to show).
          visible: root.hasFile && root._loadFailed
          text: "failed to load: " + root.currentFileName
          color: Ui.solid("red")
          font.pixelSize: 14
          font.family: Ui.fontFamily
        }

        // drag-over highlight. The warning state is live while the pointer
        // is still over the window, so an unsupported video or text file never
        // reaches the decoder and never produces a load-error line afterwards.
        Rectangle {
          anchors.fill: parent
          anchors.margins: 10
          visible: dropZone.containsDrag
          color: Ui.tint(dropZone.supported ? "accent" : "red", 0.10)
          border.color: Ui.solid(dropZone.supported ? "accent" : "red")
          border.width: 1
        }
        Column {
          anchors.horizontalCenter: parent.horizontalCenter
          anchors.bottom: parent.bottom
          anchors.bottomMargin: 90
          visible: dropZone.containsDrag
          spacing: 5

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: dropZone.supported ? "Drop to open" : "Unsupported file"
            color: dropZone.supported ? Ui.solid("foreground_0")
                                      : Ui.solid("red")
            font.pixelSize: Ui.fontL
            font.family: Ui.fontFamily
            font.weight: Font.DemiBold
          }
          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            visible: !dropZone.supported
            text: "Choose an image, video or audio file"
            color: Ui.tint("foreground_0", 0.58)
            font.pixelSize: Ui.fontM
            font.family: Ui.fontFamily
          }
        }

        // The middle button always pans. With a markup tool selected, the
        // drawing surface still owns the left button.
        MouseArea {
          readonly property bool moveTool: !root.editMode || root.editTool === "pan"

          anchors.fill: parent
          // With no file there is nothing to pan. Leaving this surface live
          // put it above the welcome column and swallowed every Open/Paste
          // press; the disabled area lets those buttons receive the click.
          visible: root.hasFile && !root.isMedia && !root.cropActive
          enabled: root.hasFile && !root.isMedia && !root.cropActive
          hoverEnabled: moveTool
          acceptedButtons: Qt.MiddleButton
            | (moveTool ? Qt.LeftButton | Qt.RightButton : Qt.NoButton)
          cursorShape: root.editMode ? Qt.OpenHandCursor : Qt.ArrowCursor

          onClicked: function(mouse) {
            if (mouse.button !== Qt.RightButton) return
            // The menu is placed in `content`, while this surface lives inside
            // the viewport inset by the info dock. Passing the local x through
            // put every menu a dock-width left of the pointer.
            const p = mapToItem(content, mouse.x, mouse.y)
            root.openMenuAt(p.x, p.y)
          }

          // Panning is a delta from the last pointer position, not an absolute
          // placement, so a press that lands off the image does not jump it and
          // the follow-on events are independent of a mid-drag window resize.
          // `mouse.button` is NoButton on a move, so the held buttons are read
          // from `mouse.buttons`; `mouse.button` only identifies the press.
          property real _lastX: 0
          property real _lastY: 0
          property real _pressX: 0
          property real _pressY: 0
          readonly property real _dragThreshold: 4
          property bool _panArmed: false
          property bool _panning: false

          onPressed: function(mouse) {
            if (mouse.button === Qt.LeftButton || mouse.button === Qt.MiddleButton) {
              root.panResetAnim.stop()
              root._zoomCommit()
              _lastX = mouse.x
              _lastY = mouse.y
              _pressX = mouse.x
              _pressY = mouse.y
              _panArmed = true
            }
          }
          onPositionChanged: function(mouse) {
            // Both a left and a middle drag move the image; a right-button
            // drag opens the context menu, not a move. Arming on the press and
            // starting only past a small threshold keeps a plain click - and
            // the jitter of a double-click - from disturbing the fit.
            if (!_panArmed) return
            if (!(mouse.buttons & (Qt.LeftButton | Qt.MiddleButton))) {
              _panArmed = false
              return
            }
            if (!_panning) {
              const travel = Math.abs(mouse.x - _pressX) + Math.abs(mouse.y - _pressY)
              if (travel < _dragThreshold) return
              _panning = true
              // A drag that starts in fit mode breaks the fit at the current
              // scale, so the image can be moved from the first press without a
              // separate zoom step and without a jump in size when the mode
              // changes.
              if (root.fitToWindow) {
                root.zoomFactor = root.viewScale
                root.fitToWindow = false
              }
            }
            root.panX += mouse.x - _lastX
            root.panY += mouse.y - _lastY
            _lastX = mouse.x
            _lastY = mouse.y
          }
          onReleased: function(mouse) {
            if (mouse.button === Qt.LeftButton || mouse.button === Qt.MiddleButton) {
              const moved = _panning
              _panArmed = false
              _panning = false
              if (moved) root._settleFitMode()
            }
          }
          onCanceled: {
            _panArmed = false
            _panning = false
          }
          onWheel: function(wheel) {
            const delta = wheel.angleDelta.y
            if (root.menuOpen || delta === 0) {
              wheel.accepted = false
              return
            }
            root._zoomStep(delta > 0 ? 1 : -1, wheel.x, wheel.y)
          }
          onDoubleClicked: function(mouse) {
            if (mouse.button !== Qt.LeftButton) return
            if (root.fitToWindow) root.zoomActual()
            else root.zoomFit()
          }
        }

        DropArea {
          id: dropZone

          anchors.fill: parent
          // Whether the payload under the pointer is something the viewer can
          // decode. Checked on entry so the overlay can warn before release.
          property bool supported: false

          function accept(drag) {
            if (!drag || !drag.hasUrls || drag.urls.length === 0) {
              dropZone.supported = false
              return
            }
            if (root.isMediaUrl(drag.urls[0])) {
              dropZone.supported = true
              return
            }
            // A dropped folder opens as a folder session (stat async;
            // the drop itself re-checks through openPath).
            const p = root.pathOf(String(drag.urls[0]))
            dropZone.supported = false
            if (!p.startsWith("/") || root.backend === null
                || root.backend === undefined) return
            root.backend.statPath(p, function(result) {
              dropZone.supported = result?.isDir === true
            }, function() { dropZone.supported = false })
          }

          // A drop would call openFile, which discards the edit session.
          // Edits outlive the dock, so the guard has to read the document and
          // not only `editMode`: a closed panel with applied marks is still
          // work a stray drop must not throw away.
          enabled: !root.editMode && !root.hasEdits()
          onEntered: function(drag) { dropZone.accept(drag) }
          onExited: { dropZone.supported = false }
          onDropped: function(drop) {
            if (!drop.hasUrls || drop.urls.length === 0) return
            // openPath branches media-file vs folder via backend stat.
            root.openPath(drop.urls[0])
          }
        }
      }

      // ---- image strip ----
      //
      // The strip follows the toolbar and the live edges of both docks.
      // The clipped slot leaves the first and last cards in reach as the
      // side panels move.
      RectangularShadow {
        x: stripSlot.x
        // The shade rides the body's bottom edge, so it does not hang under an
        // empty slot while the strip is still sliding in.
        y: stripSlot.y + strip.y + strip.height - 1
        width: stripSlot.width
        height: 1
        visible: root._stripMounted
        color: "#5c000000"
        blur: 18
        spread: 1
        z: 2.9
      }

      Item {
        id: stripSlot
        readonly property bool selectionLocked: root.cropActive || root.exportBusy || root.hasEdits()

        anchors.top: toolbar.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.leftMargin: root.infoDockWidth
        anchors.rightMargin: root.rightDockWidth
        height: root.stripH
        visible: root._stripMounted
        // A locked strip still owns hover, drag scrolling and the wheel.
        enabled: root.stripShown
        opacity: selectionLocked ? Ui.disabledOpacity : 1
        Behavior on opacity {
          enabled: root.animOn
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        clip: true
        z: 3

        Item {
          id: strip

          width: parent.width
          height: root.stripH
          y: root.stripShown ? 0 : -height
          Behavior on y {
            enabled: root.animOn
            NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
          }

          HoverHandler {
            onHoveredChanged: root.stripHovered = hovered
          }

          Rectangle {
            anchors.fill: parent
            color: Ui.solid("background_0")

            Rectangle {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              height: 1
              color: Ui.tint("foreground_0", 0.15)
            }
          }

          ListView {
            id: stripView

            readonly property real scrollEnd: Math.max(0, contentWidth - width)
            property real previousScrollEnd: 0

            anchors.fill: parent
            anchors.leftMargin: 8
            anchors.rightMargin: 8
            anchors.topMargin: 6
            anchors.bottomMargin: 7
            orientation: ListView.Horizontal
            spacing: root.stripCellGap
            clip: true
            // No delegates for a row that cannot show: a closed strip and an
            // annotation capture would each hold a screenful of decodes and
            // their pixmaps for nothing. The mounted slot outlives the exit
            // slide, so closing keeps its thumbnails until the row is gone.
            model: root._stripMounted ? root.folderModel : []
            boundsBehavior: Flickable.StopAtBounds
            // No hidden preloader: 24 offscreen Images were created before
            // this row and queued ahead of its visible cells on the image
            // thread, so a cold strip showed filenames for 4-5s before the
            // first preview landed. The cacheBuffer below keeps neighbours
            // warm once the visible row has started decoding, which is the
            // priority the strip actually needs.
            cacheBuffer: 480
            // A drag owns contentX while it lasts; a programmatic glide must
            // not fight it.
            onMovementStarted: stripScrollAnim.stop()
            // The left end rides the slot's left edge. When the strip is at
            // its right end, follow the changing scroll range frame by frame.
            onScrollEndChanged: {
              const keepEnd = !dragging && previousScrollEnd > 0.5
                && contentX >= previousScrollEnd - 0.5
              previousScrollEnd = scrollEnd
              if (keepEnd) {
                stripScrollAnim.stop()
                contentX = scrollEnd
              }
              root._stripClamp()
            }
            onContentXChanged: root._stripClamp()
            onContentYChanged: root._stripClamp()
            onCountChanged: root._stripClamp()

            delegate: Item {
              id: thumbCell

              required property int index
              required property string fileUrl
              required property string fileName

              width: root.stripCellW
              height: stripView.height
              readonly property bool current: index === root.currentIndex
              readonly property bool previewVisible: x + width > stripView.contentX
                && x < stripView.contentX + stripView.width

              Rectangle {
                anchors.fill: parent
                radius: RoundingPolicy.radius
                // Hover is a hard state change, like the shell's menus: the
                // strip is a row of targets, not a surface to watch light up.
                color: thumbMa.containsMouse
                  ? Ui.tint("foreground_0", 0.08) : "transparent"
              }

              Rectangle {
                anchors.top: parent.top
                anchors.topMargin: 5
                anchors.horizontalCenter: parent.horizontalCenter
                width: parent.width - 10
                height: parent.height - 22
                radius: RoundingPolicy.radius
                color: Ui.tint("background_2", 0.90)
                clip: true

                ThumbnailImage {
                  // The preview belongs to this cell for as long as the
                  // delegate lives. Buffered neighbors yield to visible cells.
                  requestedSource: Meta.isMedia(thumbCell.fileName) ? "" : thumbCell.fileUrl
                  decodePriority: thumbCell.previewVisible ? 0 : 2
                  fadeIn: true
                  sourceSize.width: 220
                  sourceSize.height: 660
                }

                VideoCardPreview {
                  id: videoThumb
                  path: root.pathOf(thumbCell.fileUrl)
                  requested: thumbCell.previewVisible
                }

                Icon {
                  anchors.centerIn: parent
                  visible: videoThumb.active && !videoThumb.ready
                  name: Meta.isAudio(thumbCell.fileName) ? "music" : "play"
                  size: 21
                }
              }

              Text {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 0
                text: thumbCell.fileName
                // The current frame is named, not boxed: an accent bold
                // filename is enough of a marker and leaves the thumbnail
                // itself undecorated.
                color: thumbCell.current ? Ui.solid("accent")
                  : Ui.tint("foreground_0", 0.62)
                font.pixelSize: Math.max(10, Ui.fontS)
                font.family: Ui.fontFamily
                font.weight: thumbCell.current ? Font.DemiBold : Font.Normal
                elide: Text.ElideMiddle
                horizontalAlignment: Text.AlignHCenter
              }

              MouseArea {
                id: thumbMa

                anchors.fill: parent
                enabled: !stripSlot.selectionLocked
                hoverEnabled: true
                cursorShape: Qt.ArrowCursor
                onClicked: root.selectIndex(thumbCell.index)
              }
            }
          }

          // One clock for every contentX move the strip makes: a wheel notch, a
          // keyboard step that recentres the current frame, or a click on a row
          // that is already partly off screen.
          NumberAnimation {
            id: stripScrollAnim

            target: stripView
            property: "contentX"
            duration: Ui.normalMs
            easing.type: Easing.OutCubic
          }

          // Wheel over the strip browses the row; it must not fall through to
          // the picture's cursor zoom underneath. NoButton keeps every press
          // and drag going to the list and its cells.
          MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.NoButton
            onWheel: function(wheel) {
              const delta = wheel.angleDelta.y !== 0
                ? wheel.angleDelta.y : wheel.angleDelta.x
              if (delta === 0) return
              // Wheel up (positive delta) reveals earlier items, the
              // same direction a vertical list scrolls up.
              root._stripScrollTo(stripView.contentX - delta)
              wheel.accepted = true
            }
          }
        }
      }

      // ---- keyboard shortcuts ----
      //
      // One Item that fills the content item and owns every key. It carries no
      // MouseArea, so it never takes a pointer event and never competes with
      // the viewport's drag; `focus: true` makes it the item the window hands
      // the keyboard to, which is what the window's `onActiveChanged` claims.
      // Window shortcuts, not focus-dependent Keys: panel sliders and the
      // text field own focus while they are used, and saving or undoing must
      // not go dead in that time. Undo and redo stay off while text is being
      // edited so the field keeps its own Ctrl+Z.
      Shortcut {
        sequence: "Ctrl+E"
        enabled: root.imageLoaded && !root.exportBusy && root.dialogMode === ""
        onActivated: root.toggleEdit()
      }
      // The video's adjustment dock is the video-mode twin of Ctrl+E: one
      // sequence, and the mode decides which dock it owns.
      Shortcut {
        sequence: "Ctrl+E"
        enabled: root.mediaShortcuts && videoPlayback.item?.canAdjust === true
        onActivated: root.toggleVideoAdjustments()
      }
      Shortcut {
        sequence: "Ctrl+V"
        enabled: !root.exportBusy && root.dialogMode === "" && !annotations.textActive
          && !root.videoMarkupTextActive && !root.editMode && !root.hasEdits()
        onActivated: root.requestPaste()
      }
      Shortcut {
        sequence: "Ctrl+C"
        // A focused annotation field owns the letter for its own selection;
        // the picture copy resumes when that field is not composing.
        enabled: root.hasEdits() && !root.cropActive && !root.exportBusy
          && !annotations.textActive && !root.videoMarkupTextActive && root.dialogMode === ""
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.copyEdited()
      }
      Shortcut {
        sequence: "Ctrl+S"
        enabled: root.hasEdits() && !root.cropActive && !root.exportBusy
          && root.dialogMode === ""
        onActivated: root.saveEdited()
      }
      Shortcut {
        sequence: "Ctrl+Shift+S"
        enabled: root.hasEdits() && !root.cropActive && !root.exportBusy
          && root.dialogMode === ""
        onActivated: root.openSaveDialog()
      }
      Shortcut {
        sequence: "Ctrl+Z"
        enabled: root.editHistoryShortcuts
        onActivated: root.undoEdit()
      }
      Shortcut {
        sequence: "Ctrl+Shift+Z"
        enabled: root.editHistoryShortcuts
        onActivated: root.redoEdit()
      }
      Shortcut {
        sequence: "Ctrl+Y"
        enabled: root.editHistoryShortcuts
        onActivated: root.redoEdit()
      }
      Shortcut {
        sequence: "Escape"
        enabled: root.dialogMode !== ""
        autoRepeat: false
        onActivated: root._cancelDialog()
      }
      Shortcut {
        sequence: "Escape"
        enabled: root.cropActive && root.dialogMode === ""
        onActivated: root.cancelCrop()
      }
      // Chrome and info are window shortcuts for the same reason as the edit
      // verbs: they must not go dead because a slider or a field holds focus.
      // Ctrl+H is the mnemonic twin of the toolbar's existing auto-hide eye
      // (the bars slide away once the pointer leaves); Tab is the hard hide.
      Shortcut {
        sequence: "Ctrl+H"
        enabled: root.dialogMode === "" && !root.videoMarkupTextActive
        onActivated: root.autoHideChrome = !root.autoHideChrome
      }
      // Info rides the same layer as the chrome toggle: a focused slider must
      // not swallow the letter, and the rail closes from the keyboard the way
      // the toolbar button opens it. I is free here; no annotation tool
      // claims it.
      Shortcut {
        sequence: "I"
        enabled: root.hasFile && root.dialogMode === "" && !root.cropActive
          && !annotations.textActive && !root.videoMarkupTextActive
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.toggleInfo()
      }
      // Fullscreen is a window verb like the chrome toggles: after a click on
      // the toolbar (or on a video control) focus is parked on a button and a
      // key handler no longer sees the letter. A text surface keeps its own
      // keys, so the shortcut steps out while one is composing.
      Shortcut {
        sequences: ["F", "F11"]
        enabled: root.dialogMode === "" && !annotations.textActive && !root.videoMarkupTextActive
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.toggleFullscreen()
      }
      // R is a window verb, not a key-handler one: after the picker settles,
      // focus can still be parked on a panel control, and a focus-dependent R
      // goes dead while the toolbar button keeps working. The picker's code
      // field keeps the letter only while its card is open and the field is
      // focused; save dialogs and annotation captions keep it as before.
      Shortcut {
        sequence: "R"
        enabled: root.hasFile && root.dialogMode === "" && !root.cropActive
          && !annotations.textActive && !root.videoMarkupTextActive
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.resetViewFit()
      }
      // Rotation is the one image/video command with a shared chord. The
      // handlers above own the mode-specific transform; these shortcuts only
      // route the key and preserve the controls' disabled states.
      Shortcut {
        sequence: "Ctrl+R"
        enabled: root.rotationShortcutAvailable
        autoRepeat: false
        onActivated: root.rotateWithShortcut(1)
      }
      Shortcut {
        sequence: "Ctrl+Shift+R"
        enabled: root.rotationShortcutAvailable
        autoRepeat: false
        onActivated: root.rotateWithShortcut(-1)
      }
      // Home is the same kind of window verb: the startup page is a destination
      // whether focus sits on the picture, a toolbar button or a panel slider.
      // A caption or the picker's code field keeps Home for its own cursor.
      Shortcut {
        sequence: "Home"
        enabled: root.hasFile && root.dialogMode === "" && !root.annotateSession
          && !root.cropActive && !annotations.textActive && !root.videoMarkupTextActive
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.requestHome()
      }

      Shortcut {
        sequence: "Left"
        enabled: root.mediaShortcuts
        onActivated: videoPlayback.item?.seekBy(-5000)
      }
      Shortcut {
        sequence: "Right"
        enabled: root.mediaShortcuts
        onActivated: videoPlayback.item?.seekBy(5000)
      }
      Shortcut {
        sequence: ","
        enabled: root.mediaShortcuts && videoPlayback.item?.hasVideo === true
          && videoPlayback.item?.playing === false
        onActivated: videoPlayback.item?.stepFrame(-1)
      }
      Shortcut {
        sequence: "."
        enabled: root.mediaShortcuts && videoPlayback.item?.hasVideo === true
          && videoPlayback.item?.playing === false
        onActivated: videoPlayback.item?.stepFrame(1)
      }
      // Space is the player's transport, not the focused control's activator.
      // The transport buttons opt out of click focus, and this shortcut keeps
      // the key working even after a click lands on a control that still has
      // the window's focus through some other path.
      Shortcut {
        sequence: "Space"
        enabled: root.mediaShortcuts
        autoRepeat: false
        onActivated: videoPlayback.item?.togglePlayback()
      }
      // Q quits from the image and video viewer through the window's close
      // guard: clean files leave at once, unsaved edits take the save prompt.
      // Dialogs and text entry keep the letter.
      Shortcut {
        sequence: "Q"
        enabled: root.hasFile && root.dialogMode === "" && !root._homeTransition
          && !annotations.textActive && !root.videoMarkupTextActive
          && !(root.editMode && editPanel.pickerOpen && editPanel.codeFocused)
        onActivated: root.requestClose()
      }

      Shortcut {
        sequence: "Ctrl+Left"
        enabled: root.mediaShortcuts
        onActivated: root.prevImage()
      }
      Shortcut {
        sequence: "Ctrl+Right"
        enabled: root.mediaShortcuts
        onActivated: root.nextImage()
      }
      Shortcut {
        sequence: "Up"
        enabled: root.mediaShortcuts
        onActivated: videoPlayback.item?.stepVolume(1)
      }
      Shortcut {
        sequence: "Down"
        enabled: root.mediaShortcuts
        onActivated: videoPlayback.item?.stepVolume(-1)
      }

      Item {
        id: keyHandler

        anchors.fill: parent
        focus: true

        Keys.onPressed: function(event) {
          if (root.dialogMode !== "" || root.videoMarkupTextActive) return
          // Alt+arrows turn. Claimed here rather than as a window Shortcut so
          // a focused annotation text field keeps its own Alt+Left/Right
          // cursor movement instead of spinning the picture.
          if ((event.modifiers & Qt.AltModifier)
              && (event.key === Qt.Key_Left || event.key === Qt.Key_Right)) {
            event.accepted = true
            if (root.imageLoaded && !root.exportBusy)
              root.rotateEdit(event.key === Qt.Key_Left ? -1 : 1)
            return
          }
          // A modified letter belongs to a window verb, not to a tool key:
          // Ctrl+H is the chrome toggle and must not select the hand on its
          // way through. Modified keys are left to the Shortcuts above.
          if (event.modifiers & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)) return
          if (root.editMode && !annotations.textActive) {
            // One catalog owns the letters, their tips and the tool ids. The
            // event text is the printable key, so a layout that reports the
            // letter separately from its key code still selects the tool.
            const tool = AnnotationCatalog.toolForShortcut(event.text)
            if (tool !== "") {
              event.accepted = true
              root.setEditTool(tool)
              return
            }
          }
          switch (event.key) {
          // Bare arrows browse. Alt+arrows were claimed as turns above.
          case Qt.Key_Left: if (!root.isMedia) root.prevImage(); break
          case Qt.Key_Right: if (!root.isMedia) root.nextImage(); break
          case Qt.Key_Plus: case Qt.Key_Equal: if (!root.isMedia) root.zoomIn(); break
          case Qt.Key_Minus: if (!root.isMedia) root.zoomOut(); break
          case Qt.Key_0: if (!root.isMedia) root.zoomActual(); break
          case Qt.Key_R: root.resetViewFit(); break
          // Space is owned by the video Shortcut above. Repeating it here
          // would toggle twice if a focus change let both paths see the key.
          case Qt.Key_Tab: root.uiHidden = !root.uiHidden; break
          case Qt.Key_Escape:
            // The menu is the top layer while it is up, so Escape dismisses it
            // before it reaches the window state.
            if (root.menuOpen) {
              root.closeMenu()
              break
            }
            if (root.slideOpen) {
              root.slideOpen = false
              break
            }
            if (root.editMode) {
              root.toggleEdit()
              break
            }
            // The media docks are temporary lanes like the edit dock: close
            // the one on top before Escape reaches fullscreen.
            if (root.isMedia) {
              const playback = videoPlayback.item
              if (playback?.trimOpen === true) {
                playback.trimOpen = false
                break
              }
              if (playback?.adjustmentsOpen === true) {
                playback.adjustmentsOpen = false
                break
              }
            }
            // The window's own `visibility` is the state, not a flag of ours:
            // Escape leaves fullscreen and nothing else, so it cannot close a
            // windowed viewer out from under the user.
            if (root.win.visibility === Window.FullScreen)
              root.toggleFullscreen()
            break
          }
        }
      }

      // ---- overlay top toolbar ----
      //
      // All controls live in one right-aligned cluster. There is no title and
      // no left-side brand: the picture and the status bar already say what
      // this window is. The bar overlays the image so it can slide away without
      // re-fitting the picture; fullscreen always auto-hides it, and the
      // auto-hide toggle enables the same behaviour in a window. The surface
      // is solid so controls never pick up the picture's colours through it;
      // a faint edge and a soft drop shadow do the separation instead.
      Rectangle {
        id: toolbar

        anchors.left: parent.left
        anchors.right: parent.right
        height: root.topBarH
        y: root.topbarShown ? 0 : -height - 2
        color: Ui.solid("background_0")
        z: 6

        Behavior on y {
          enabled: root.animOn
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        HoverHandler {
          onHoveredChanged: root.toolbarHovered = hovered
        }

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 1
          color: Ui.tint("foreground_0", 0.15)
        }

        // The bar itself swallows presses: a drag that starts on its empty
        // area must not pan the picture underneath. The controls are later
        // siblings, so they stay above this catcher.
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.AllButtons
          onWheel: function(wheel) { wheel.accepted = true }
        }

        RowLayout {
          id: toolbarRow

          anchors.fill: parent
          anchors.leftMargin: 12
          anchors.rightMargin: 12
          spacing: 0

          // Navigation, orientation and scale belong together on the left.
          // Keeping them off the right leaves that side to the session-level
          // toggles, where the eye no longer has to parse a nine-button stack.
          IconBtn {
            // Video browsing lives in the transport lane for same-family
            // steps; these chevrons stay available to cross into an image.
            Layout.leftMargin: 0
            tip: root.isMedia ? "Previous file (Ctrl+Left)" : "Previous file (Left)"
            // `hasFile`, not `imageLoaded`: the arrows stay usable while the
            // next frame is still decoding, but they go quiet the moment Home
            // starts and stay quiet on the welcome page.
            enabled: root.canStepFile
            onClicked: root.prevImage()
            Icon { names: ["chevron-left"]; size: 18; anchors.centerIn: parent }
          }
          IconBtn {
            tip: root.isMedia ? "Next file (Ctrl+Right)" : "Next file (Right)"
            enabled: root.canStepFile
            onClicked: root.nextImage()
            Icon { names: ["chevron-right"]; size: 18; anchors.centerIn: parent }
          }

          ToolDivider { present: !root.isMedia }

          // The edit dock owns orientation while it is open, so these two are
          // visibly disabled rather than removed: the control stays where the
          // hand last found it, and the dock's section is the live one.
          IconBtn {
            present: !root.isMedia
            tip: "Rotate left (Ctrl+Shift+R)"
            enabled: root.imageLoaded && !root.editMode && !root.exportBusy
            onClicked: root.rotateCCW()
            Icon { names: ["rotate-ccw"]; size: 18; anchors.centerIn: parent }
          }
          IconBtn {
            present: !root.isMedia
            tip: "Rotate right (Ctrl+R)"
            enabled: root.imageLoaded && !root.editMode && !root.exportBusy
            onClicked: root.rotateCW()
            Icon { names: ["rotate-cw"]; size: 18; anchors.centerIn: parent }
          }

          ToolDivider { present: !root.isMedia }

          IconBtn {
            present: !root.isMedia
            tip: "Zoom out (-)"
            enabled: root.imageLoaded && !root.cropActive
            onClicked: root.zoomOut()
            Icon { names: ["zoom-out"]; size: 18; anchors.centerIn: parent }
          }
          IconBtn {
            present: !root.isMedia
            tip: "Zoom in (+)"
            enabled: root.imageLoaded && !root.cropActive
            onClicked: root.zoomIn()
            Icon { names: ["zoom-in"]; size: 18; anchors.centerIn: parent }
          }
          // Photos keep the top-bar fullscreen control because they have no
          // seek lane; video owns the same verb in its transport. The glyph
          // follows the live compositor state, not the last click.
          IconBtn {
            present: !root.isMedia
            tip: root.fullscreen ? "Leave fullscreen (F)" : "Fullscreen (F)"
            onClicked: root.toggleFullscreen()
            Icon {
              names: root.fullscreen ? ["minimize"] : ["maximize"]
              size: 18
              anchors.centerIn: parent
            }
          }
          IconBtn {
            present: !root.isMedia
            tip: "Reset view (R)"
            enabled: root.imageLoaded && root.viewModified && !root.cropActive
            onClicked: root.resetViewFit()
            Icon { names: ["update"]; size: 18; anchors.centerIn: parent }
          }

          ToolDivider { present: !root.isMedia }

          // The strip is a browsing aid, so it sits with the other navigation
          // controls rather than with the session toggles on the right.
          IconBtn {
            tip: root.annotateSession
              ? "Image strip is unavailable while annotating"
              : !root.stripAvailable
                ? (root.isMedia ? "No other media in this folder" : "No other images in this folder")
                : (root.stripOpen ? "Hide file strip" : "File strip")
            active: root.stripOpen && root.stripAvailable
            enabled: root.hasFile && root.stripAvailable && !root.cropActive
            onClicked: root.toggleStrip()
            Icon {
              name: "grid"
              size: 18
              anchors.centerIn: parent
              colorKey: parent.active ? "accent" : "foreground_0"
            }
          }
          // Slideshow. A click opens its settings while idle and stops a
          // running show; a right click always opens the settings.
          IconBtn {
            id: slideBtn

            present: !root.isMedia
            tip: root.annotateSession
              ? "Slideshow is unavailable while annotating"
              : !root.slideActive && root.slideFolder === ""
                && !root.otherImageAvailable
                ? "No other images in this folder"
                : root.slideActive ? "Stop slideshow" : "Slideshow"
            enabled: root.slideAvailable
            active: root.slideOpen || root.slideActive
            onClicked: {
              if (root.slideActive) root.stopSlideshow()
              else root.slideOpen = !root.slideOpen
            }
            onRightClicked: {
              if (!root.annotateSession) root.slideOpen = !root.slideOpen
            }
            Icon {
              names: [root.slideActive ? "pause" : "images"]
              size: 18
              anchors.centerIn: parent
              colorKey: parent.active ? "accent" : "foreground_0"
            }
          }

          Item { Layout.fillWidth: true }

          IconBtn {
            id: imageEditBtn

            present: !root.isMedia
            tip: root.editMode
              ? (root.hasEdits() ? "Done editing (Ctrl+E) — middle-click resets"
                : "Done editing (Ctrl+E)")
              : (root.hasFile && root.hasEdits()
                ? "Edit image (Ctrl+E) — middle-click resets" : "Edit image (Ctrl+E)")
            active: root.editMode
            enabled: root.imageLoaded && !root.exportBusy
            onClicked: root.toggleEdit()
            // Middle-click is the quick exit for an open session: clear the
            // document's effects and put the dock away, so the next click on
            // Edit starts from a clean panel. With the dock closed it still
            // resets in place without reopening the panel.
            onMiddleClicked: {
              if (root.hasFile && root.hasEdits()) root.resetAllEdits()
              if (root.editMode) root.toggleEdit()
            }
            AccentIcon {
              name: "pencil"
              size: 18
              anchors.centerIn: parent
              accent: imageEditBtn.active || (root.hasFile && root.hasEdits())
            }
          }
          IconBtn {
            id: videoEditBtn

            // Colour adjustments need a picture to grade: an audio file has
            // no dock to open, so the control stays out of its toolbar
            // instead of sitting there disabled under a video label.
            present: root.isMedia && videoPlayback.item?.hasVideo === true
            tip: videoPlayback.item?.effectsApplied === true
              ? "Video adjustments (Ctrl+E) — middle-click resets"
              : "Video adjustments (Ctrl+E)"
            active: videoPlayback.item?.adjustmentsOpen === true
            enabled: videoPlayback.item?.canAdjust === true
            onClicked: root.toggleVideoAdjustments()
            // The video twin of imageEditBtn: markup and a grade survive the
            // dock closing, so the glyph keeps the accent, and a middle click
            // resets both effect classes in place.
            onMiddleClicked: {
              const playback = videoPlayback.item
              if (!playback) return
              if (playback.effectsApplied === true) playback.resetEffects()
              // The same quick exit as the photo Edit control: a reset while
              // the dock is open also closes it.
              if (playback.adjustmentsOpen === true) playback.adjustmentsOpen = false
            }
            AccentIcon {
              name: "settings-general"
              size: 18
              anchors.centerIn: parent
              accent: videoEditBtn.active || videoPlayback.item?.effectsApplied === true
            }
          }
          IconBtn {
            tip: root.infoOpen ? "Hide file info (I)" : "File info (I)"
            active: root.infoOpen && root.hasFile
            enabled: root.hasFile
            onClicked: root.toggleInfo()
            Icon {
              name: "info"
              size: 18
              anchors.centerIn: parent
              colorKey: parent.active ? "accent" : "foreground_0"
            }
          }

          ToolDivider {}

          // Auto-hide is an opt-in for windowed use; fullscreen always reveals
          // on edge hover. The closed eye is the auto-hiding state.
          IconBtn {
            tip: root.autoHideChrome ? "Keep bars visible (Ctrl+H)"
              : "Auto-hide bars (Ctrl+H)"
            active: root.autoHideChrome
            onClicked: root.autoHideChrome = !root.autoHideChrome
            Icon {
              // The shipped eye pair is part of the recolorable set, so use
              // the single-name path: the `names` fallback chain bypasses
              // Icons.url and would leave the active glyph foreground-colored.
              name: root.autoHideChrome ? "eye-closed" : "eye"
              size: 18
              anchors.centerIn: parent
              colorKey: parent.active ? "accent" : "foreground_0"
            }
          }

          // The welcome page is a destination, not a transient state, so Home
          // owns the last section rather than sitting among the view toggles.
          ToolDivider {}
          IconBtn {
            tip: "Home"
            enabled: root.hasFile && !root.exportBusy && !root.annotateSession
            onClicked: root.requestHome()
            Icon { names: ["home"]; size: 18; anchors.centerIn: parent }
          }
        }
      }

      // Cast from the underside of the toolbar. A sibling at z 5.5 sits above
      // the open docks (z 5) but below the toolbar itself (z 6), so the docks
      // receive the shade while the bar stays clean.
      RectangularShadow {
        x: toolbar.x
        y: toolbar.y + toolbar.height - 1
        width: toolbar.width
        height: 1
        visible: root.topbarShown
        color: "#5c000000"
        blur: 18
        spread: 1
        z: 5.5
      }

      // ---- slideshow settings ----
      //
      // A popover under the toolbar, centred on its own button. It is a
      // sibling of the chrome rather than a child of the button, so a short
      // window cannot clip it and the dock below it is never covered by two
      // surfaces at once. The x still maps from the button: anchoring the
      // panel to the window's right edge put it nowhere near the icon it
      // belongs to.
      DismissNet {
        z: 24
        gate: root.slideOpen
        onDismissed: root.slideOpen = false
      }

      // While the settings are open the popover owns the pointer: no toolbar
      // glyph lights up underneath. This catcher takes hover but no button,
      // so clicks still fall through to the dismiss net and the panel above.
      MouseArea {
        anchors.fill: parent
        z: 24.1
        enabled: root.slideOpen && root.topbarShown
        hoverEnabled: true
        acceptedButtons: Qt.NoButton
      }

      SoftShadow {
        host: slidePanel
        blur: 22
        color: "#80000000"
        visible: slidePanel.visible
        z: 24.5
      }

      Rectangle {
        id: slidePanel

        visible: root.slideOpen && root.topbarShown
        anchors.top: toolbar.bottom
        anchors.topMargin: 6
        width: 300
        x: {
          // The button is a direct child of the toolbar row. Summing the live
          // offsets keeps the panel under it when the toolbar's presence
          // changes; `mapToItem` here would capture the first layout point
          // because its x/y reads happen inside C++.
          const mid = toolbar.x + toolbarRow.x + slideBtn.x + slideBtn.width / 2
          return Math.max(12, Math.min(parent.width - width - 12,
            mid - width / 2))
        }
        height: slideColumn.implicitHeight + 28
        z: 25
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_0", 0.24)

        Column {
          id: slideColumn

          x: 14
          y: 14
          width: parent.width - 28
          spacing: 10

          SliderRow {
            width: parent.width
            label: "Interval"
            value: root.slideMs / 1000
            from: root.slideMinMs / 1000
            to: root.slideMaxMs / 1000
            step: 1
            resetValue: 5
            displayDecimals: 0
            displaySuffix: " s"
            onMoved: function(v) { root.slideMs = Math.round(v) * 1000 }
          }

          Row {
            width: parent.width
            spacing: 5

            Text {
              id: slideFolderCaption
              text: "Folder"
              color: Ui.tint("foreground_0", 0.58)
              font.pixelSize: Ui.fontM
              font.family: Ui.fontFamily
            }
            Dot {
              id: slideFolderDot
              anchors.verticalCenter: parent.verticalCenter
              color: Ui.tint("foreground_0", 0.58)
            }
            Text {
              width: parent.width - slideFolderCaption.implicitWidth
                - slideFolderDot.implicitWidth - 10
              text: root.slideFolderLabel
              color: root.slideFolder !== "" ? Ui.solid("accent")
                : Ui.tint("foreground_0", 0.72)
              font.pixelSize: Ui.fontM
              font.family: Ui.fontFamily
              font.weight: root.slideFolder !== "" ? Font.DemiBold : Font.Normal
              elide: Text.ElideMiddle
            }
          }

          Row {
            width: parent.width
            spacing: 8

            DialogButton {
              width: (parent.width - parent.spacing) / 2
              label: root.slideFolderBusy ? "Choosing…" : "Choose folder"
              enabled: !root.slideFolderBusy
              onClicked: root.chooseSlideFolder()
            }
            DialogButton {
              width: (parent.width - parent.spacing) / 2
              label: "This folder"
              enabled: root.slideFolder !== ""
              onClicked: root.useCurrentFolder()
            }
          }

          Row {
            width: parent.width
            spacing: 8

            DialogButton {
              width: (parent.width - parent.spacing) / 2
              label: root.slideActive ? "Stop" : "Start"
              primary: !root.slideActive
              enabled: root.hasFile || root.folderModel.count > 0
                || root.slideFolder !== ""
              onClicked: {
                if (root.slideActive) root.stopSlideshow()
                else root.startSlideshow()
              }
            }
            DialogButton {
              width: (parent.width - parent.spacing) / 2
              label: "Close"
              onClicked: root.slideOpen = false
            }
          }
        }
      }

      // ---- media info dock ----
      //
      // Mirror of the edit dock on the left. It spans the full height and hands
      // the pinned bars' heights to its panel, so its content clears permanent
      // chrome. An auto-hide bar slides over the dock without moving it.
      // The shadow is a sibling outside the clipped dock: a halo drawn inside
      // the dock would be clipped at the edge it is supposed to fall across.
      // The source is the whole panel, as on the edit dock: the panel covers
      // it, and the blur that falls past the right edge is the visible shade.
      // A one-pixel source at the edge was too faint to read.
      RectangularShadow {
        // Mirror of the edit dock's shadow. A one-pixel source at the dock's
        // right edge was too faint to read; the panel still covers the source,
        // and the blur that falls to the right is what makes the edge.
        x: infoDock.x
        y: infoDock.y
        width: infoDock.width
        height: infoDock.height
        visible: infoDock.width > 1
        color: "#48000000"
        blur: 24
        spread: 1
        z: 4
      }

      Item {
        id: infoDock

        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        width: root.infoDockWidth
        visible: width > 0
        enabled: root.infoReveal
        clip: true
        z: 5

        Loader {
          id: infoPanelLoader

          width: root.infoDockFullWidth
          height: infoDock.height
          active: root._infoPanelUsed
          source: Qt.resolvedUrl("MediaPlayerInfoPanel.qml")

          onLoaded: {
            // The panel follows the overlay bars independently of the image fit.
            item.topInset = Qt.binding(() => root.toolbarInset)
            item.bottomInset = Qt.binding(() => root.statusInset)
            item.fileName = Qt.binding(() => root.currentFileName)
            item.fileIcon = Qt.binding(() => root.fileIcon)
            item.fileTypeKey = Qt.binding(() => root.fileTypeKey)
            item.busy = Qt.binding(() => root.infoBusy)
            item.error = Qt.binding(() => root.infoError)
            item.info = Qt.binding(() => root.infoData)
          }
        }

        // The picture surface sits under this dock and owns the wheel-to-zoom
        // gesture. Flickable only consumes a notch while its content can still
        // move, so at either end (and over the header) the notch escaped into
        // the canvas. This catcher takes every wheel event over the whole rail,
        // forwards it to the panel's Flickable, and consumes it; NoButton and
        // no hover leave clicks and the header icon hover untouched.
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.NoButton
          onWheel: function(wheel) {
            const delta = wheel.angleDelta.y !== 0
              ? wheel.angleDelta.y : wheel.angleDelta.x
            if (delta !== 0) infoPanelLoader.item?.scrollBy(-delta)
            wheel.accepted = true
          }
        }
      }

      // ---- edit dock ----
      //
      // The dock spans the full height behind both bars. The panel insets only
      // for pinned chrome, so its title and footer stay put while an auto-hide
      // bar slides over the dock. Its width is the animated value, while the
      // panel itself keeps its 320px width and slides in from the right behind
      // the dock's clip; the viewport follows that width, so the picture moves
      // with the dock instead of resizing in a separate beat.
      RectangularShadow {
        x: editDock.x
        y: editDock.y
        width: editDock.width
        height: editDock.height
        visible: editDock.width > 1
        color: "#48000000"
        blur: 24
        spread: 1
        z: 4
      }

      Item {
        id: editDock

        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.right: parent.right
        width: root.editDockWidth
        visible: width > 0
        clip: true
        z: 5

        Item {
          id: editPanel

          width: root.editDockFullWidth
          height: editDock.height

          readonly property bool pickerOpen: editPanelLoader.item
            ? editPanelLoader.item.pickerOpen === true : false
          readonly property bool codeFocused: editPanelLoader.item
            ? editPanelLoader.item.codeFocused === true : false

          Loader {
            id: editPanelLoader

            anchors.fill: parent
            active: root._editPanelUsed
            asynchronous: false
            source: Qt.resolvedUrl("MediaPlayerEditPanel.qml")

            onLoaded: {
              const panel = item
              panel.width = Qt.binding(() => root.editDockFullWidth)
              panel.height = Qt.binding(() => editDock.height)
              panel.active = Qt.binding(() => root.editMode)
              // Same rule as the Info rail: a revealed overlay bar reshapes the
              // dock's local chrome, while fitTop/fitBottom remain pinned-only.
              panel.topInset = Qt.binding(() => root.toolbarInset)
              panel.bottomInset = Qt.binding(() => root.statusInset)

              panel.adjust = Qt.binding(() => root.editAdjust)
              panel.tool = Qt.binding(() => root.editTool)
              panel.ink = Qt.binding(() => root.editInk)
              panel.customColor = Qt.binding(() => root.editCustomInk)
              panel.penWidth = Qt.binding(() => root.editPenWidth)
              panel.fontSize = Qt.binding(() => root.editFontSize)
              panel.canUndo = Qt.binding(() => annotations.canUndo || root.canUndoCrop)
              panel.canRedo = Qt.binding(() => annotations.canRedo || root.canRedoCrop)
              panel.dirty = Qt.binding(() => root.hasEdits())
              panel.viewModified = Qt.binding(() => root.viewModified)
              panel.hasStrokes = Qt.binding(() => annotations.hasStrokes || annotations.preview !== null)
              panel.hasInk = Qt.binding(() => annotations.hasInk)
              panel.cropActive = Qt.binding(() => root.cropActive)
              panel.loading = Qt.binding(() => root._switchingFile)
              panel.busy = Qt.binding(() => root.exportBusy || root.copyBusy)
              panel.copyBusy = Qt.binding(() => root.copyBusy)

              panel.adjustMoved.connect(function(key, value) { root.setAdjust(key, value) })
              panel.toolSelected.connect(function(tool) { root.setEditTool(tool) })
              panel.inkSelected.connect(function(color) { root.editInk = color })
              panel.customInkSelected.connect(function(color) {
                root.editCustomInk = color
                root.editInk = color
              })
              panel.penWidthMoved.connect(function(width) { root.editPenWidth = width })
              panel.fontSizeMoved.connect(function(size) { root.editFontSize = size })
              panel.undoRequested.connect(function() { root.undoEdit() })
              panel.redoRequested.connect(function() { root.redoEdit() })
              panel.clearRequested.connect(function() { root.clearEditStrokes() })
              panel.rotateRequested.connect(function(direction) { root.rotateEdit(direction) })
              panel.resetRequested.connect(function() { root.resetViewFit() })
              panel.cropRequested.connect(function() { root.beginCrop() })
              panel.saveRequested.connect(function() { root.saveEdited() })
              panel.saveAsRequested.connect(function() { root.openSaveDialog() })
              panel.copyRequested.connect(function() { root.copyEdited() })
              // The picker's code field releases the keyboard when it closes or
              // settles. Give the single-letter viewer verbs (R, B, H,...) their
              // handler back instead of leaving focus on a now-hidden field.
              panel.keyboardReleased.connect(function() {
                if (root.dialogMode !== "" || !root.win.active) return
                Qt.callLater(function() {
                  if (root.dialogMode === "" && root.win.active)
                    keyHandler.forceActiveFocus()
                })
              })
              panel.resetAllRequested.connect(function() { root.resetAllEdits() })
              panel.doneRequested.connect(function() { root.toggleEdit() })
            }
          }
        }
      }

      // ---- context menu ----
      //
      // In-window, not a popup surface: the viewer is a plain toplevel, so the
      // menu is an item above the chrome and needs no second window to be
      // reachable. The net underneath is what dismisses it - a press anywhere
      // else closes the menu instead of reaching the picture behind it.
      DismissNet {
        z: 20
        gate: root.menuOpen
        onDismissed: root.closeMenu()
      }

      ContextMenu {
        objectName: "mediaContextMenu"
        // The viewer owns the open flag and every entry closes it explicitly,
        // so activation must not break the `open` binding with its own close.
        autoClose: false
        open: root.menuOpen
        point: Qt.point(root.menuX, root.menuY)
        boundWidth: content.width
        boundHeight: content.height
        z: 21
        entries: root.menuEntries

        onActivated: entry => root.runMenuEntry(entry.action)
      }

      // ---- status bar ----
      //
      // Full width and pinned to the bottom. It is solid like the toolbar, but
      // deliberately has no shadow of its own: the bottom edge of the window
      // already closes the composition. It only appears once a picture exists,
      // so opening the viewer slides it up from below instead of showing an
      // empty strip on the welcome screen.
      // The slot is anchored to the window's bottom; only the strip inside it
      // carries the reveal offset. Putting the offset on a bottom-bound y made
      // every window resize animate the bar toward the new height, so it
      // visibly detached from the bottom edge and caught up a moment later.
      Item {
        id: statusbarSlot

        visible: !root.isMedia
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: root.statusBarH
        z: 6

        Rectangle {
          id: statusbar

          anchors.left: parent.left
          anchors.right: parent.right
          height: parent.height
          y: root.statusbarShown ? 0 : height + 2
          color: Ui.solid("background_0")

          Behavior on y {
            enabled: root.animOn
            NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
          }

          HoverHandler {
            onHoveredChanged: root.statusbarHovered = hovered
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: 1
            color: Ui.tint("foreground_0", 0.14)
          }

          // The bar owns its whole rect: a drag begun on its empty area must not
          // reach the pan surface under the window. Nothing later in this stack
          // is a control, so the catcher can cover all of it.
          MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onWheel: function(wheel) { wheel.accepted = true }
          }

          RowLayout {
            id: statusRow

            anchors.fill: parent
            anchors.leftMargin: 14
            anchors.rightMargin: 14
            spacing: 10

            // The file's own facts stay on the left: the name, then the size and
            // its place in the folder, each with its own icon. A faint dot
            // between each pair keeps a long name from reading as part of the
            // size. This is a layout, not a plain Row: the shared line height
            // comes from the icons too, so every item sits on the centre line.
            RowLayout {
              spacing: 8
              Layout.alignment: Qt.AlignVCenter

              StatusReading {
                glyph: "file"
                value: root.currentFileName
                separator: false
                maxTextWidth: root.win.width * 0.35
              }

              StatusReading {
                glyph: "package"
                value: root.fileSizeText
                tone: 0.58
              }

              StatusReading {
                glyph: "file-folder"
                value: root.filePositionText
                tone: 0.58
              }
            }

            Item { Layout.fillWidth: true }

            // The view's readings sit on the right: resolution and zoom.
            Row {
              spacing: 9
              Layout.alignment: Qt.AlignVCenter

              StatusReading {
                glyph: "crop"
                value: root.dimensionsText
                separator: false
              }

              // While the picture loads, the zoom reading's slot
              // belongs to the busy glyph: the percentage would only
              // be measuring a fit that has not landed yet.
              Row {
                spacing: 6
                visible: root._imageLoading
                anchors.verticalCenter: parent.verticalCenter

                Rectangle {
                  width: 4
                  height: 4
                  radius: 2
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.dimensionsText !== ""
                  color: Ui.tint("foreground_0", 0.28)
                }

                BusySpinner {
                  size: 13
                  opacity: 0.62
                  anchors.verticalCenter: parent.verticalCenter
                  // A genuine busy indicator, not decoration: it
                  // turns at its set pace even with shell animations
                  // off (BusySpinner's documented exemption).
                  running: root._imageLoading
                }
              }

              StatusReading {
                glyph: "search"
                show: !root._imageLoading
                value: Format.percent(root.viewScale)
                separator: root.dimensionsText !== ""
              }
            }
          }
        }
      }

      // ---- in-window prompts and Save As ----
      //
      // A real in-window modal instead of QtQuick.Dialogs' FileDialog: the
      // platform picker's fallback layout is not ours to align, and this form
      // uses the same type scale and field chrome as the edit dock. It also
      // gives the close and overwrite decisions one place to live.
      Item {
        id: dialogLayer

        anchors.fill: parent
        // Input follows the open mode and the exit fade, never the mount
        // flag alone. A modal that has faded out but not yet been retired
        // must never eat a click meant for the toolbar; this is the layer
        // every control sits under. The mode term keeps the card focusable
        // on the frame it opens, before its entrance animation advances.
        enabled: root.dialogMode !== "" || root.dialogReveal > 0
        visible: root._dialogMounted
        z: 40

        Rectangle {
          anchors.fill: parent
          color: Ui.tint("background_0", 0.62)
          opacity: root.dialogReveal
        }

        MouseArea {
          anchors.fill: parent
          enabled: root.dialogMode !== "" || root.dialogReveal > 0
        }

        SoftShadow {
          host: dialogCard
          blur: 28
          color: "#90000000"
          // The backdrop and card fade on close; the halo must follow them or
          // it hangs over the picture for the rest of the close animation.
          opacity: root.dialogReveal
          visible: root.dialogReveal > 0
        }

        Rectangle {
          id: dialogCard

          anchors.centerIn: parent
          width: Math.min(root.dialogKind === "save" ? 540 : 430,
            Math.max(280, content.width - 48))
          height: dialogColumn.implicitHeight + 40
          opacity: root.dialogReveal
          scale: 0.97 + 0.03 * root.dialogReveal
          radius: RoundingPolicy.radius
          color: Ui.solid("background_1")
          border.width: 1
          border.color: Ui.tint("foreground_0", 0.22)

          Column {
            id: dialogColumn

            x: 20
            y: 20
            width: parent.width - 40
            spacing: 12

            Text {
              width: parent.width
              text: root.dialogKind === "close" ? "Unsaved changes"
                : root.dialogKind === "overwrite" ? "Overwrite image?"
                : "Save edited image"
              color: Ui.solid("foreground_0")
              font.pixelSize: 17
              font.family: Ui.fontFamily
              font.weight: Font.DemiBold
            }

            Text {
              width: parent.width
              visible: root.dialogKind !== "save"
              text: root.dialogKind === "close"
                ? "Save your changes to "
                  + (root.currentFileName === "" ? "this image" : root.currentFileName)
                  + (root._homePending ? " before leaving this image?"
                    : " before closing?")
                : "Replace " + SU.basename(root.pendingOverwriteTarget)
                  + " with the edited image?"
              color: Ui.tint("foreground_0", 0.72)
              font.pixelSize: Ui.fontM
              font.family: Ui.fontFamily
              wrapMode: Text.WordWrap
            }

            Column {
              width: parent.width
              visible: root.dialogKind === "save"
              spacing: 6

              Text {
                text: "Folder"
                color: Ui.tint("foreground_0", 0.68)
                font.pixelSize: Ui.fontS
                font.family: Ui.fontFamily
              }

              Rectangle {
                width: parent.width
                height: 36
                radius: RoundingPolicy.radius
                color: Ui.solid("background_2")
                border.width: 1
                border.color: saveFolderInput.activeFocus
                  ? Ui.tint("accent", 0.7) : Ui.tint("foreground_0", 0.16)

                TextInput {
                  id: saveFolderInput

                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: 10
                  anchors.rightMargin: 10
                  text: root.saveFolder
                  color: Ui.solid("foreground_0")
                  selectionColor: Ui.solid("accent")
                  selectedTextColor: Ui.solid("background_0")
                  font.pixelSize: Ui.fontM
                  font.family: Ui.fontFamily
                  selectByMouse: true
                  clip: true
                  onTextEdited: root.saveFolder = text
                }
              }

              Text {
                text: "File name"
                color: Ui.tint("foreground_0", 0.68)
                font.pixelSize: Ui.fontS
                font.family: Ui.fontFamily
              }

              Rectangle {
                width: parent.width
                height: 36
                radius: RoundingPolicy.radius
                color: Ui.solid("background_2")
                border.width: 1
                border.color: saveNameInput.activeFocus
                  ? Ui.tint("accent", 0.7) : Ui.tint("foreground_0", 0.16)

                TextInput {
                  id: saveNameInput

                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: 10
                  anchors.rightMargin: 10
                  text: root.saveName
                  color: Ui.solid("foreground_0")
                  selectionColor: Ui.solid("accent")
                  selectedTextColor: Ui.solid("background_0")
                  font.pixelSize: Ui.fontM
                  font.family: Ui.fontFamily
                  selectByMouse: true
                  clip: true
                  onTextEdited: root.saveName = text
                  onAccepted: root._submitSaveDialog()
                }
              }
            }

            Text {
              width: parent.width
              visible: root.saveError !== ""
              text: root.saveError
              color: Ui.solid("red")
              font.pixelSize: Ui.fontS
              font.family: Ui.fontFamily
              wrapMode: Text.WordWrap
            }

            Item {
              width: parent.width
              height: 34

              Row {
                anchors.right: parent.right
                spacing: 8

                DialogButton {
                  visible: root.dialogKind === "close"
                  label: "Discard"
                  danger: true
                  onClicked: root._promptDiscard()
                }
                DialogButton {
                  visible: root.dialogKind === "close"
                  label: "Cancel"
                  onClicked: root._cancelDialog()
                }
                DialogButton {
                  visible: root.dialogKind === "close"
                  label: "Save"
                  primary: true
                  onClicked: root._promptSaveAndClose()
                }

                DialogButton {
                  visible: root.dialogKind === "overwrite"
                  label: "Cancel"
                  onClicked: root._cancelDialog()
                }
                DialogButton {
                  visible: root.dialogKind === "overwrite"
                  label: "Overwrite"
                  danger: true
                  onClicked: root._confirmOverwrite()
                }

                DialogButton {
                  visible: root.dialogKind === "save"
                  label: "Cancel"
                  onClicked: root._cancelDialog()
                }
                DialogButton {
                  visible: root.dialogKind === "save"
                  label: root._saveCheckBusy ? "Checking..." : "Save"
                  primary: true
                  enabled: !root._saveCheckBusy
                  onClicked: root._submitSaveDialog()
                }
              }
            }
          }
        }
      }

    }
  }
}
