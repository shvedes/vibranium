pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "DocumentViewerUtils.js" as Utils
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// Visual chrome of the Document Viewer window: layout, tool rail, sidebar
// host, tab bar, shadows, context menus, tooltips, dialogs and toast.
// All authoritative state and actions stay on the window holder (win).
Item {
  id: content

  property var win: null

  readonly property Item viewportRef: viewportFrame
  readonly property Item sidebarLoaderRef: sidebarLoader
  readonly property var pageMenuRef: pageMenu
  readonly property var tabMenuRef: tabMenu
  readonly property var sidebarMenuRef: sidebarMenu
  readonly property var dialogsRef: dialogs

  anchors.fill: parent
  focus: true
  clip: true

  Keys.onPressed: event => win.handleKey(event)
  Keys.onReleased: event => {
    if (event.key === Qt.Key_Space) {
      if (!event.isAutoRepeat) win.spaceHeld = false
      event.accepted = true
    }
  }

  Loader {
    active: content.win !== null
    sourceComponent: Component {
      DocumentViewerShortcuts {
        win: content.win
      }
    }
  }

  Rectangle {
    anchors.fill: parent
    color: Ui.solid("background_0")
  }

  DropArea {
    id: fileDrop
    anchors.fill: parent
    z: 900
    onEntered: win._dropHover = true
    onExited: win._dropHover = false
    onDropped: drop => {
      win._dropHover = false
      if (!drop.hasUrls) return
      for (let i = 0; i < drop.urls.length; i++) {
        const path = FileUri.localAbsolutePath(String(drop.urls[i] ?? ""))
        if (path !== "") {
          drop.accept(Qt.CopyAction)
          win.requestOpenPath(path)
          return
        }
      }
    }
  }

  Rectangle {
    objectName: "documentViewerDropOverlay"
    anchors.fill: parent
    z: 899
    visible: win._dropHover
    color: Ui.tint("background_0", 0.72)
    border.width: 2
    border.color: Ui.tint("accent", 0.75)

    Column {
      anchors.centerIn: parent
      spacing: 8

      Icon {
        anchors.horizontalCenter: parent.horizontalCenter
        name: "file"
        size: 34
        colorKey: "accent"
      }
      Text {
        anchors.horizontalCenter: parent.horizontalCenter
        text: "Release to open"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontL
        font.bold: true
      }
    }
  }

  DocumentViewerViewport {
    id: viewportFrame
    objectName: "documentViewerViewport"

    win: root
    anchors.left: win.hasDoc ? sidebarHost.right : content.left
    anchors.right: content.right
    // With auto-hide tabs the tab bar is an overlay: the viewport keeps a
    // constant height so showing/hiding tabs never resizes or reflows the
    // document (or shifts its scroll position).
    anchors.top: win.hasDoc && !win.hideTabsOnScroll
      ? tabBar.bottom : topBar.bottom
    anchors.bottom: win.hasDoc ? bottomBar.top : content.bottom
  }

  Rectangle {
    id: toolRail

    visible: win.hasDoc
    anchors.left: parent.left
    anchors.top: topBar.bottom
    anchors.bottom: bottomBar.top
    width: 46
    z: 30
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)

    Flickable {
      anchors.fill: parent
      contentWidth: width
      contentHeight: railColumn.implicitHeight + 16
      clip: true
      boundsBehavior: Flickable.StopAtBounds

      Column {
        id: railColumn

        x: Math.round((toolRail.width - width) / 2)
        y: 8
        spacing: 2

        Repeater {
          model: win.tools
          delegate: IconButton {
            required property var modelData

            width: 36
            height: 34
            flat: true
            takesFocus: false
            iconSize: 17
            name: modelData.icon
            glyph: modelData.glyph
            colorKey: win.tool === modelData.id ? "accent" : "foreground_0"
            glyphColorKey: win.tool === modelData.id ? "accent" : "foreground_0"
            selected: win.tool === modelData.id
            tipText: modelData.tip
            tipSide: "right"
            // Signatures are PDF-only; keep the tool disabled for
            // view-only/non-PDF formats.
            enabled: modelData.id !== "signature" || win.editableDocument
            Accessible.name: modelData.label
            onClicked: win.setTool(modelData.id)
          }
        }
      }
    }
  }

  Item {
    id: sidebarHost

    objectName: "documentViewerSidebarHost"
    visible: win.hasDoc
    anchors.left: toolRail.right
    anchors.top: topBar.bottom
    anchors.bottom: bottomBar.top
    z: 25
    clip: true
    width: win.sidebarVisible ? win.sidebarWidth : 0

    Behavior on width {
      enabled: MotionPolicy.enabled && !win._sidebarResizing
      NumberAnimation {
        duration: Ui.normalMs
        easing.type: Easing.OutCubic
      }
    }

    Timer {
      id: sidebarHideTimer

      interval: Ui.normalMs
      repeat: false
    }

    Connections {
      target: root
      function onSidebarVisibleChanged() {
        if (win.sidebarVisible) sidebarHideTimer.stop()
        else if (win.hasDoc) sidebarHideTimer.restart()
      }
    }

    // The sidebar is built on demand and kept alive until the host width
    // close animation finishes; hiding does not keep an object around.
    Loader {
      id: sidebarLoader

      x: sidebarHost.width - win.sidebarWidth
      y: 0
      width: win.sidebarWidth
      height: sidebarHost.height
      active: win.hasDoc && (win.sidebarVisible || sidebarHideTimer.running)
      sourceComponent: sidebarComponent
    }

    Component {
      id: sidebarComponent

      DocumentViewerSidebar {
        win: root
        width: win.sidebarWidth
        height: sidebarHost.height
      }
    }

    Item {
      id: sidebarResizeHandle

      objectName: "documentViewerSidebarResizeHandle"
      visible: win.sidebarVisible
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: 7
      z: 4

      Rectangle {
        anchors.right: parent.right
        width: 1
        height: parent.height
        color: resizeMouse.pressed || resizeMouse.containsMouse
          ? Ui.tint("accent", 0.75) : Ui.tint("foreground_1", 0.12)
      }

      MouseArea {
        id: resizeMouse

        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.SplitHCursor
        preventStealing: true
        property real startGlobalX: 0
        property real startWidth: 0

        onPressed: mouse => {
          const gp = mapToItem(null, mouse.x, mouse.y)
          startGlobalX = gp.x
          startWidth = win.sidebarWidth
          win._sidebarResizing = true
        }
        onPositionChanged: mouse => {
          if (!pressed) return
          const gp = mapToItem(null, mouse.x, mouse.y)
          win.sidebarWidth = Utils.clamp(Math.round(startWidth + gp.x - startGlobalX),
            180, 520)
        }
        onReleased: {
          win._sidebarResizing = false
          win._persistPrefs()
        }
        onCanceled: {
          win._sidebarResizing = false
          win._persistPrefs()
        }
      }
    }
  }

  DocumentViewerTopBar {
    id: topBar

    win: root
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    z: 200
  }

  Rectangle {
    id: tabBar

    objectName: "documentViewerTabBar"
    visible: win.hasDoc
    enabled: !(win.hideTabsOnScroll && win._tabsHidden)
    anchors.left: sidebarHost.right
    anchors.right: content.right
    // Auto-hide slides the overlay behind the top bar instead of
    // animating its height, so the document layout stays untouched.
    y: topBar.height
      - (win.hideTabsOnScroll && win._tabsHidden ? height : 0)
    height: visible ? 32 : 0
    // Auto-hide follows scrolling, which stays animated even when
    // animations are disabled, so the slide always animates.
    Behavior on y {
      enabled: true
      NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
    }
    Behavior on height {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
    }
    z: 180
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.mix("background_1", "foreground_1", 0.08)
    clip: true

    readonly property real plusWidth: 36
    readonly property real tabWidth: {
      const n = win._isList(win.tabList) ? win.tabList.length : 0
      return n > 0 ? Math.max(1, (width - plusWidth) / n) : 0
    }

    Repeater {
      model: win.tabList

      delegate: Rectangle {
        id: tabChip

        required property var modelData
        required property int index
        readonly property bool current: modelData.active === true
        readonly property bool dirty: modelData.dirty === true
        readonly property bool pinned: win._tabPinned(String(modelData.path ?? ""))

        objectName: "documentViewerTabItem"
        x: index * tabBar.tabWidth
        y: 0
        width: tabBar.tabWidth
        height: tabBar.height
        color: tabChip.current ? Ui.tint("accent", 0.13)
          : (tabMouse.containsMouse ? Ui.tint("foreground_1", 0.05) : "transparent")

        Rectangle {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          width: 1
          height: Math.max(1, parent.height - 12)
          color: Ui.tint("foreground_1", 0.12)
        }

        Rectangle {
          visible: tabChip.current
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 2
          color: Ui.solid("accent")
        }

        Icon {
          objectName: "documentViewerTabBookmark"
          anchors.left: parent.left
          anchors.leftMargin: 7
          anchors.verticalCenter: parent.verticalCenter
          name: "book"
          size: 12
          colorKey: tabChip.current ? "accent" : "foreground_1"
          opacity: tabChip.current ? 1 : 0.62
        }

        Rectangle {
          objectName: "documentViewerTabDirty"
          visible: tabChip.dirty
          anchors.left: parent.left
          anchors.leftMargin: 23
          anchors.verticalCenter: parent.verticalCenter
          width: 7
          height: 7
          radius: 3.5
          color: Ui.solid("accent")
        }

        Text {
          objectName: "documentViewerTabLabel"
          anchors.left: parent.left
          anchors.leftMargin: tabChip.dirty ? 37 : 25
          anchors.right: parent.right
          anchors.rightMargin: tabChip.pinned ? 42 : 28
          anchors.verticalCenter: parent.verticalCenter
          text: String(tabChip.modelData.title ?? "Untitled")
          color: tabChip.current ? Ui.solid("foreground_0")
            : Ui.tint("foreground_1", 0.66)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          font.bold: tabChip.current
          elide: Text.ElideMiddle
        }

        Icon {
          objectName: "documentViewerTabPin"
          visible: tabChip.pinned
          anchors.right: parent.right
          anchors.rightMargin: 27
          anchors.verticalCenter: parent.verticalCenter
          name: "pin"
          size: 10
          colorKey: "#f1ac4b"
        }

        MouseArea {
          id: tabMouse
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
          onClicked: function(mouse) {
            if (mouse.button === Qt.RightButton) {
              const gp = mapToItem(content, mouse.x, mouse.y)
              win._openTabContextMenu(Number(tabChip.modelData.id) || 0, gp.x, gp.y)
            } else if (mouse.button === Qt.MiddleButton) {
              win._closeTab(Number(tabChip.modelData.id) || 0)
            } else {
              win._activateTab(Number(tabChip.modelData.id) || 0)
            }
          }
        }

        IconButton {
          objectName: "documentViewerTabClose"
          anchors.right: parent.right
          anchors.rightMargin: 4
          anchors.verticalCenter: parent.verticalCenter
          name: "xmark"
          hoverColorKey: "red"
          animationsEnabled: MotionPolicy.enabled
          slotSize: 20
          iconSize: 11
          flat: true
          takesFocus: false
          onClicked: win._closeTab(Number(tabChip.modelData.id) || 0)
        }
      }
    }

    IconButton {
      objectName: "documentViewerNewTab"
      anchors.right: parent.right
      anchors.rightMargin: 4
      anchors.verticalCenter: parent.verticalCenter
      name: "plus"
      tipText: "Open document"
      tipSide: "bottom"
      slotSize: 26
      iconSize: 14
      flat: true
      takesFocus: false
      onClicked: win.requestOpenPicker()
    }
  }

  DocumentViewerBottomBar {
    id: bottomBar

    win: root
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    z: 200
    visible: win.hasDoc
  }

  // Faint chrome shadows cast over the document view.
  Rectangle {
    objectName: "documentViewerSidebarShadow"
    visible: win.hasDoc && win.sidebarVisible
    anchors.left: sidebarHost.right
    anchors.top: sidebarHost.top
    anchors.bottom: sidebarHost.bottom
    width: 14
    z: 26
    gradient: Gradient {
      orientation: Gradient.Horizontal
      GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.14) }
      GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.0) }
    }
  }
  Rectangle {
    objectName: "documentViewerTabBarShadow"
    visible: win.hasDoc && tabBar.height > 0
    opacity: win.hideTabsOnScroll && win._tabsHidden ? 0 : 1
    Behavior on opacity {
      enabled: true
      NumberAnimation { duration: 120; easing.type: Easing.OutCubic }
    }
    anchors.left: tabBar.left
    anchors.right: tabBar.right
    anchors.top: tabBar.bottom
    height: 10
    z: 179
    gradient: Gradient {
      GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.12) }
      GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.0) }
    }
  }
  Rectangle {
    objectName: "documentViewerStatusBarShadow"
    visible: win.hasDoc
    anchors.left: sidebarHost.right
    anchors.right: content.right
    anchors.bottom: bottomBar.top
    height: 10
    z: 199
    gradient: Gradient {
      GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 0.0) }
      GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 0.14) }
    }
  }

  // ---- application menu ------------------------------------------------
  Rectangle {
    anchors.fill: parent
    visible: win.menuOpen
    z: 250
    color: "transparent"

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: wheel => wheel.accepted = true
      onClicked: win.menuOpen = false
    }
  }

  ContextMenu {
    id: appMenu

    objectName: "documentViewerMenu"
    autoClose: false
    open: win.menuOpen
    entries: win.menuEntries
    placement: "point"
    point: Qt.point(content.width - 8, topBar.height + 4)
    boundWidth: content.width
    boundHeight: content.height
    edge: 8
    z: 440
    onActivated: entry => {
      win.menuOpen = false
      if (entry !== null && entry !== undefined && entry.payload !== null
          && entry.payload !== undefined
          && String(entry.payload.act ?? "") === "openRecent") {
        win._runContextAction(entry)
      } else {
        win.runMenu(entry.id)
      }
    }
  }

  // Clicking empty space dismisses a page context menu. Right-click is
  // left free so another annotation can open its own menu in one click.
  Item {
    anchors.fill: parent
    visible: win.contextMenuOpen || win.tabMenuOpen || win.sidebarMenuOpen
    z: 435

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.MiddleButton
      onWheel: wheel => wheel.accepted = true
      onClicked: {
        if (win.contextMenuOpen) {
          win.closeContextMenus()
          const sa = win.selectedAnnot
          win.selectedAnnot = null
          if (sa !== null && sa !== undefined)
            win.bumpPageOverlay(Number(sa.page))
        } else {
          win.closeContextMenus()
        }
      }
    }
  }

  ContextMenu {
    id: pageMenu

    objectName: "documentViewerPageContextMenu"
    entries: win.contextMenuEntries
    placement: "point"
    point: win.contextMenuPoint
    boundWidth: content.width
    boundHeight: content.height
    edge: 8
    z: 445
    onActivated: entry => win._runContextAction(entry)
    onClosed: if (win.contextMenuOpen) win.contextMenuOpen = false
  }

  ContextMenu {
    id: tabMenu

    objectName: "documentViewerTabContextMenu"
    entries: win.tabMenuEntries
    placement: "point"
    point: win.tabMenuPoint
    boundWidth: content.width
    boundHeight: content.height
    edge: 8
    z: 446
    onActivated: entry => win._runContextAction(entry)
    onClosed: if (win.tabMenuOpen) win.tabMenuOpen = false
  }

  ContextMenu {
    id: sidebarMenu

    objectName: "documentViewerSidebarPageContextMenu"
    entries: win.sidebarMenuEntries
    placement: "point"
    point: win.sidebarMenuPoint
    boundWidth: content.width
    boundHeight: content.height
    edge: 8
    z: 447
    onActivated: entry => win._runContextAction(entry)
    onClosed: if (win.sidebarMenuOpen) win.sidebarMenuOpen = false
  }

  Card {
    id: noteTip

    objectName: "documentViewerNoteTooltip"
    visible: win.hoverNote !== null && win.hoverNote !== undefined
    captureInput: false
    z: 430
    width: Math.min(280, Math.max(120, content.width - 24))
    height: noteTipLabel.implicitHeight + 2 * Ui.outerPad
    x: Utils.clamp(Number(win.hoverNote?.x ?? 0) - width / 2, 8,
      Math.max(8, content.width - width - 8))
    y: Utils.clamp(Number(win.hoverNote?.y ?? 0) + 14,
      topBar.height + (win.hasDoc ? tabBar.height : 0) + 8,
      Math.max(topBar.height + (win.hasDoc ? tabBar.height : 0) + 8,
        content.height - height - 8))

    Text {
      id: noteTipLabel
      anchors.left: parent.contentArea.left
      anchors.right: parent.contentArea.right
      anchors.top: parent.contentArea.top
      text: String(win.hoverNote?.text ?? "")
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      wrapMode: Text.WordWrap
    }
  }

  Card {
    id: linkTip

    objectName: "documentViewerLinkTooltip"
    visible: win.hoverLinkTip !== null && win.hoverLinkTip !== undefined
    captureInput: false
    z: 430
    width: Math.min(360, Math.max(120, content.width - 24))
    height: linkTipLabel.implicitHeight + 2 * Ui.outerPad
    x: Utils.clamp(Number(win.hoverLinkTip?.x ?? 0) - width / 2, 8,
      Math.max(8, content.width - width - 8))
    y: {
      const minY = topBar.height + (win.hasDoc ? tabBar.height : 0) + 8
      const cy = Number(win.hoverLinkTip?.y ?? 0)
      const above = cy - height - 10
      if (above >= minY) return above
      return Utils.clamp(cy + 16, minY, Math.max(minY, content.height - height - 8))
    }

    Text {
      id: linkTipLabel
      anchors.left: parent.contentArea.left
      anchors.right: parent.contentArea.right
      anchors.top: parent.contentArea.top
      text: String(win.hoverLinkTip?.text ?? "")
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      wrapMode: Text.WrapAnywhere
      textFormat: Text.PlainText
    }
  }

  // ---- modal dialogs ---------------------------------------------------
  DocumentViewerDialogs {
    id: dialogs

    win: root
    anchors.fill: parent
    z: 500
  }

  // ---- external picker shield -----------------------------------------
  Rectangle {
    anchors.fill: parent
    visible: win.externalPickerOpen
    z: 700
    color: Ui.tint("background_0", 0.45)

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.AllButtons
      onWheel: wheel => wheel.accepted = true
    }
  }

  // ---- toast -----------------------------------------------------------
  Card {
    id: toastCard

    objectName: "documentViewerToast"
    property bool _booted: false
    property real progress: win.toastActive && _booted ? 1 : 0
    Component.onCompleted: Qt.callLater(function() { toastCard._booted = true })
    visible: win.toastActive || progress > 0.001
    opacity: progress
    z: 480
    captureInput: false
    x: Math.round(content.width - width - 14)
    y: content.height - (win.hasDoc ? bottomBar.height : 0) - height - 8
    width: Math.min(content.width - 32, toastLabel.implicitWidth + 2 * Ui.outerPad)
    height: toastLabel.implicitHeight + 2 * Ui.outerPad

    Behavior on progress {
      enabled: MotionPolicy.enabled
      Glide {}
    }
    transform: Translate { y: 12 * (1 - toastCard.progress) }

    Text {
      id: toastLabel

      anchors.centerIn: parent.contentArea
      text: win.toastText
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      width: Math.min(implicitWidth, content.width - 64)
    }
  }
  }
