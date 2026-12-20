pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Host 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0

// The standalone picker's toplevel: a VbAppWindow hosting the moved
// FilePickerWindow over the in-process PickerService. Presentation is
// driven by the service's own state (`visible` is exactly "a request
// is on screen"), so the C++ PortalService reaches the window with
// typed present/dismiss calls through the pickerSession context object
// - no socket, no shell. The backend session is owned here: started on
// the first present edge, ended once the queue has drained (a queued
// follow-up settles through the same visit and never churns it).
//
// The window title is deliberately stable ("Vibranium File Picker"):
// the Hyprland float/center window rule matches it exactly.
VbAppWindow {
  id: win

  appId: "org.freedesktop.impl.portal.desktop.vibranium"
  autoSaveGeometry: false
  title: "Vibranium File Picker"
  width: 1220
  height: 700
  minimumWidth: 780
  minimumHeight: 520
  color: Ui.solid("background_0")
  visible: service.isOpen

  // A compositor close (WM button, keyboard shortcut) dismisses the
  // visit exactly like the window's Cancel button; the window itself
  // never closes while the service lives (the idle timer in C++ owns
  // process exit).
  onCloseRequested: {
    service.dismiss()
    vetoClose()
  }

  readonly property bool firstPageReady: pickerContent.firstPageReady

  property PickerService _service: PickerService {
    id: service
    objectName: "pickerService"
    session: pickerSession
  }
  readonly property var pickerService: service

  readonly property string _fileManagerBackend: {
    const generation = String(VbPaths.generationRoot ?? "")
    if (generation === "") return ""
    const candidate = generation + "/bin/vb-app-file-manager"
    const info = VbHost.statPath(candidate)
    return info && info.ok === true && info.isFile === true ? candidate : ""
  }

  property FilePickerBackend _backend: FilePickerBackend {
    pinnedBackendPath: win._fileManagerBackend
  }

  // Context binding for the Common tiers (the shell binds its
  // singletons in ContextBinding.qml; the portal binds host facts).
  // Theme palette and paths are live; motion/settings/hyprland keep
  // the VbContext stub defaults (animations on, speed 1), matching a
  // plain-host app with no settings daemon behind it.
  property QtObject _themeAdapter: QtObject {
    id: themeAdapter
    property var palette: ({})
    property int rev: 0
    readonly property var _fallbacks: ({
      background_0: "#141414", background_1: "#242424",
      background_2: "#393939", background_3: "#434343",
      foreground_0: "#dfdfdf", foreground_1: "#d5d5d5",
      accent: "#8a8a8a", red: "#877070", green: "#728872",
      yellow: "#8d8872", blue: "#728391", cyan: "#728b8d",
      orange: "#8f7d70", purple: "#7d7691", pink: "#c46e8f",
      white: "#e1cdb7"
    })
    function color(key) {
      void themeAdapter.rev
      const value = themeAdapter.palette[String(key ?? "")]
      if (value !== undefined) return String(value)
      return themeAdapter._fallbacks[String(key ?? "")] ?? "#000000"
    }
    property VbFileView _paletteFile: VbFileView {
      path: VbPaths.vibraniumState + "/theme/qs.json"
      preload: false
      watchChanges: true
      printErrors: false
      onLoaded: themeAdapter._landed()
      onFileChanged: {
        themeAdapter._paletteFile.reload()
        themeAdapter._paletteFile.text()
      }
    }
    function _landed() {
      let doc = null
      try { doc = JSON.parse(String(themeAdapter._paletteFile.text() ?? "")) } catch (e) { doc = null }
      if (doc !== null && typeof doc === "object") {
        themeAdapter.palette = doc
        themeAdapter.rev++
      }
    }
    Component.onCompleted: themeAdapter._paletteFile.text()
  }

  property PickerIcons _icons: PickerIcons {
    iconsDir: VbPaths.asset("icons")
    palette: themeAdapter.palette
    paletteRev: themeAdapter.rev
  }

  readonly property QtObject _pathsAdapter: QtObject {
    property string home: VbPaths.home
    property string config: VbPaths.configHome
    property string state: VbPaths.vibraniumState
    property string cache: VbPaths.cacheHome
    property string runtime: VbPaths.vibraniumRuntime
  }

  readonly property QtObject _hostAdapter: QtObject {
    property var screens: VbHost.screens
    property string fontFamily: VbHost.fontFamily !== "" ? VbHost.fontFamily : "Sans"
    function env(name) { return VbHost.env(name) }
  }

  Component.onCompleted: {
    VbContext.theme = themeAdapter
    VbContext.paths = win._pathsAdapter
    VbContext.host = win._hostAdapter
    VbContext.icons = win._icons
    VbContext.appIcons = AppIcons
  }

  Connections {
    target: pickerSession

    function onPresent(request) {
      service.present(request)
    }
    function onDismiss(id) {
      service.dismissIf(id)
    }
  }

  // Backend session lifetime: start on the present edge, end once
  // the queue has fully drained (generation-guarded so a queued
  // follow-up presented in the same turn never churns the session).
  property int _backendGen: 0
  Connections {
    target: service
    function onCurrentChanged() {
      if (service.current !== null) {
        win._backendGen++
        win._backend.startSession()
      } else {
        const gen = ++win._backendGen
        Qt.callLater(function() {
          if (gen === win._backendGen && service.current === null)
            win._backend.endSession()
        })
      }
    }
  }

  FilePickerWindow {
    id: pickerContent
    objectName: "pickerWindow"
    service: service
    backend: win._backend
  }

  // Loading status bar: the surface chrome the shell picker showed
  // while the first listing page settled (spinner + text, fading with
  // the same first-page edge the window publishes).
  Rectangle {
    objectName: "filePickerLoadingStatusBar"
    visible: service.isOpen && !pickerContent.firstPageReady
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 26
    color: Ui.solid("background_1")

    Divider {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
    }

    BusySpinner {
      id: startupSpinner
      anchors.left: parent.left
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      size: 12
      colorKey: "foreground_1"
      asynchronous: false
      running: service.isOpen && win.visible
    }

    Text {
      anchors.left: startupSpinner.right
      anchors.leftMargin: Ui.m
      anchors.verticalCenter: parent.verticalCenter
      text: "Loading…"
      color: Ui.solid("foreground_1")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }
}
