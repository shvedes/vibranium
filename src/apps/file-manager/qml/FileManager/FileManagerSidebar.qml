pragma ComponentBehavior: Bound

// Places, bookmarks, networks, disks and the sidebar resize/scroll chrome for
// the File Manager window. The window owns every fact this panel reads: the
// folder and device inventories, sidebarWidth, compact reveal, modal state
// and bookmark drop index/line; this component renders the sidebar and routes
// activation, context menus, reordering, resize and drop cues back through
// `window`. The pure width clamp and bookmark insertion-line geometry live in
// FileManagerSidebarLayout.js.
import QtQuick
import Vibranium.Common.Ui 1.0
import "FileManagerSidebarLayout.js" as SidebarLayout

Item {
  id: root

  required property var window
  required property var content
  required property var panelReveal

  // The four children below are direct siblings inside the body. Keeping them
  // above the listing, split and preview chrome preserves the original z
  // order now that they share one wrapper item; the compact edge dwell reveal
  // lives at z 60 in `content` and still paints over the whole body.
  z: (root.window.compactLayout || root.window.compactReveal > 0.001 ? 40 : 0) + 21

  // The sidebar row implementation is shared with the File Picker
  // (shell/common/file/FileSidebarRow.qml); this alias only supplies
  // the File Manager's modal suppression and content item.
  component SidebarRow: FileSidebarRow {
    suppressed: root.window.modalActive
    hostItem: root.content
    tallObjectName: "fileManagerDeviceRow"
    bookmarkStarObjectName: "fileManagerBookmarkStar"
    deviceProgressObjectName: "fileManagerDeviceProgress"
    deviceUsageObjectName: "fileManagerDeviceUsageBar"
  }

  // One reorderable device section. Rows keep their uniform 36px height,
  // follow the pointer while dragging, and the other rows animate into the
  // gap. Rows are declared through the column's rowContent path, so the
  // shared engine owns the slots, the shift animation and the single
  // accent insertion line.
  component DeviceColumn: SidebarReorderColumn {
    id: deviceList
    objectName: "fileManagerDeviceColumn"
    property var devices: []
    rows: devices
    rowHeight: 36
    rowGap: 2
    collapseCheck: row => root.window._deviceRemoveKeys[root.window._deviceKey(row)] === true

    rowContent: Component {
      Item {
        id: deviceRow

        property int rowIndex: -1
        property var rowData: ({})

        anchors.fill: parent

        SidebarRow {
          width: parent.width
          // The row owns its own animated height; overriding it here made
          // hiding a disk collapse instantly while bookmarks glided.
          rowHeight: deviceList.rowHeight
          iconName: String(deviceRow.rowData?.icon ?? "")
          label: root.window._deviceLabel(deviceRow.rowData)
          path: String(deviceRow.rowData?.path ?? "")
          tipLines: root.window._deviceTipLines(deviceRow.rowData)
          tipSide: "top"
          usageRatio: root.window._deviceUsageRatio(deviceRow.rowData)
          tall: true
          reorderable: true
          reorderIndex: deviceRow.rowIndex
          busy: root.window._deviceBusyKey === root.window._deviceKey(deviceRow.rowData)
            || (root.window._networkBusyKey !== ""
              && root.window._networkBusyKey
                === root.window._networkUriKey(deviceRow.rowData?.uri))
          dimmed: root.window._deviceHidden(deviceRow.rowData)
          settleInsert: root.window._deviceRevealKeys[root.window._deviceKey(deviceRow.rowData)] === true
          settleRemove: root.window._deviceRemoveKeys[root.window._deviceKey(deviceRow.rowData)] === true
          recentMount: String(deviceRow.rowData?.device ?? "") === root.window._recentMountDevice
          active: deviceRow.rowData?.mounted !== false && !root.window.focusTrashOpen
            && root.window.focusDir === deviceRow.rowData?.path
          onActivated: root.window._activateDevice(deviceRow.rowData)
          onMiddleClicked: root.window._openDeviceInNewTab(deviceRow.rowData)
          onContextMenu: (point) => root.window._openDeviceMenu(deviceRow.rowData, point)
          onReorderBegin: (at, sceneY) => deviceList.beginDrag(at, sceneY)
          onReorderDrag: (at, sceneY) => deviceList.updateDrag(sceneY)
          onReorderDrop: (at, sceneY) => {
            deviceList.updateDrag(sceneY)
            deviceList.endDrag()
          }
          onReorderCancel: deviceList.cancelDrag()
        }
      }
    }
  }

  // Bookmark rows keep the same drag-reorder and reveal vocabulary as the
  // drive lists, but they are a plain folder list, so every row is 30px.
  // The bookmark list implementation is shared with the File Picker
  // (shell/common/file/FileBookmarkColumn.qml); this alias supplies
  // the File Manager's settle state and navigation actions.
  component BookmarkColumn: FileBookmarkColumn {
    currentPath: root.window.focusTrashOpen ? "" : root.window.focusDir
    removePath: root.window._bookmarkRemovePath
    newPath: root.window._bookmarkNewPath
    rowRole: "fileManagerBookmarkRow"
    bookmarksReady: root.window.bookmarksStore.bookmarksReady
    hostItem: root.content
    suppressed: root.window.modalActive
    onActivated: (path) => root.window._openLocation(path, true)
    onMiddleClicked: (path) => root.window._openInNewTab(path, false)
    onContextMenu: (row, point) => root.window._openBookmarkMenu(row, point)
    onStarClicked: (path) => root.window._removeBookmarkAnimated(path)
  }

  function _resizeSidebar(x) {
    root.window.sidebarWidth = SidebarLayout.clampSidebarWidth(x)
  }

  function _commitSidebarWidth() {
    root.window.controller.app.setPref("sidebarWidth", Math.round(root.window.sidebarWidth))
  }

  // The pointer's Y over the bookmarks list decides which visible row the
  // dragged folder goes before. The line is drawn at that row boundary, not
  // as a whole-section highlight.
  function bookmarkDropAt(x, y) {
    if (!root.window.prefs.sidebarOpen || sidebar.width < 1
        || typeof bookmarksSection === "undefined"
        || typeof bookmarkColumn === "undefined")
      return false
    const at = bookmarksSection.mapToItem(root.content, 0, 0)
    const colAt = bookmarkColumn.mapToItem(root.content, 0, 0)
    const rows = root.window.bookmarkedRows
    const rowRects = []
    for (let i = 0; i < bookmarkColumn.rows.length; i++) {
      const row = bookmarkColumn.rowItem(i)
      rowRects.push(row === null || row === undefined ? null
        : { y: row.y, height: row.height })
    }
    const drop = SidebarLayout.bookmarkDrop(
      { x: at.x, y: at.y, width: bookmarksSection.width, height: bookmarksSection.height },
      { x: colAt.x, y: colAt.y, width: bookmarkColumn.width, height: bookmarkColumn.height },
      bookmarkHeader.height, rows.length, rowRects, { x: x, y: y })
    root.window._bookmarkDropIndex = drop.index
    root.window._bookmarkDropLineY = drop.lineY
    return drop.inside
  }

        Rectangle {
          id: sidebar
          objectName: "fileManagerSidebar"

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: root.window.sidebarWidth
          visible: root.window.sidebarLayoutWidth > 0.5 || root.panelReveal.reveal > 0.001
          z: root.window.compactLayout || root.window.compactReveal > 0.001 ? 40 : 0
          clip: true
          color: Ui.solid("background_1")
          opacity: root.window.compactLayout
            ? Math.max(root.panelReveal.reveal,
              root.window.sidebarLayoutWidth / Math.max(1, root.window.sidebarWidth)) : 1
          // Entering compact slides the docked panel out while the file view
          // takes its space; in the settled compact state the same transform
          // hides it until the hover reveal opens it. Leaving compact reverses
          // the same expression, so an interrupted resize has one geometry.
          transform: Translate { x: root.panelReveal.panelX }
          HoverHandler {
            id: sidebarPanelHover
            onHoveredChanged: root.panelReveal.panelHovered = hovered
          }
          // While the compact overlay is open the panel owns the wheel, even
          // when its own column has nothing left to scroll: without this the
          // listing underneath jumped whenever the pointer happened to rest
          // on a non-scrolling part of the panel.
          WheelHandler {
            enabled: root.window.compactLayout && root.panelReveal.overlayOpen
            onWheel: (wheel) => wheel.accepted = true
          }

          Flickable {
            id: sideFlick
            anchors.fill: parent
            anchors.margins: Ui.s
            contentWidth: width
            contentHeight: sideColumn.height
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            TapHandler { onTapped: root.window._focusView() }
            Column {
              id: sideColumn
              width: sideFlick.width
              spacing: 1

              Item {
                id: placesSection
                objectName: "fileManagerPlaces"
                width: parent.width
                readonly property bool shown: root.window.prefs.sidebarPlaces !== false
                // Content growth does not animate; only the fold does. That
                // keeps a startup bookmark load from sliding the section in.
                property real fold: shown ? 1 : 0
                height: placesColumn.implicitHeight * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                Column {
                  id: placesColumn
                  width: parent.width
                  spacing: 1
                  FileSidebarHeader { text: "PLACES" }
                  Repeater {
                    model: root.window.places
                    delegate: SidebarRow {
                      required property var modelData
                      rowRole: "fileManagerPlaceRow"
                      iconName: modelData.icon
                      label: modelData.label
                      path: modelData.path
                      active: !root.window.focusTrashOpen && root.window.focusDir === modelData.path
                      usable: true
                      onActivated: root.window._openLocation(modelData.path, true)
                      onMiddleClicked: root.window._openInNewTab(modelData.path, false)
                      onContextMenu: (point) => root.window._openPlaceMenu(modelData, point)
                    }
                  }
                  SidebarRow {
                    iconName: "trash"
                    label: "Trash"
                    path: "trash:"
                    // The glyph dims while the Trash holds nothing and comes
                    // back to full ink with its first item. The state comes
                    // from the backend inventory, so it is already correct on
                    // the first frame after launch.
                    iconOpacity: root.window.controller.app.trashEmpty ? 0.7 : 1
                    active: root.window.focusTrashOpen
                    onActivated: root.window._openTrash(true)
                    onContextMenu: (point) => root.window._openTrashMenu(point)
                  }
                  Item { width: parent.width; height: 4 }
                }
              }

              Rectangle {
                id: bookmarksSection
                objectName: "fileManagerBookmarks"
                readonly property bool shown: root.window.prefs.sidebarBookmarks !== false
                width: parent.width
                property real fold: shown ? 1 : 0
                height: (bookmarkHeader.height + bookmarkColumn.height) * fold
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }
                radius: RoundingPolicy.radius
                // The insertion line is the whole drop cue. Filling or
                // outlining the section made the drag feel heavier than the
                // single row it was about.
                color: "transparent"
                border.width: 0
                clip: true

                FileSidebarHeader {
                  id: bookmarkHeader
                  text: "BOOKMARKS"
                }

                Item {
                  id: bookmarkListHost
                  objectName: "fileManagerBookmarkList"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: bookmarkHeader.bottom
                  anchors.bottom: parent.bottom
                  clip: true

                  BookmarkColumn {
                    id: bookmarkColumn
                    objectName: "fileManagerBookmarkColumn"
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    rows: root.window.bookmarkedRows
                    onMoved: (from, to) => root.window._moveBookmark(from, to)
                  }
                }

                Rectangle {
                  objectName: "fileManagerBookmarkDropLine"
                  visible: root.window._bookmarkDragHot && root.window._bookmarkDropLineY >= 0
                  x: 1
                  width: parent.width - 2
                  y: root.window._bookmarkDropLineY
                  height: 2
                  radius: 1
                  color: Ui.solid("accent")
                  z: 12
                }

              }

              Item {
                id: networksSection
                objectName: "fileManagerNetworks"
                readonly property bool shown: root.window.prefs.sidebarNetworks !== false
                width: parent.width
                property real fold: shown ? 1 : 0
                height: networksColumn.height * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                                  Column {
                    id: networksColumn
                    width: parent.width
                    // The same rhythm as the Disks column: 36px rows separated
                    // by two pixels, with the usage meter inside the row.
                    spacing: 2

                  Item {
                    id: networksHeader
                    objectName: "fileManagerNetworksHeader"
                    width: parent.width
                    height: 36
                    Row {
                      anchors.left: parent.left
                      anchors.leftMargin: Ui.s
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: 7
                      Item {
                        id: networksTitleSwap
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.max(networksCapsTitle.implicitWidth,
                          networksActionTitle.implicitWidth)
                        height: Math.max(networksCapsTitle.implicitHeight,
                          networksActionTitle.implicitHeight)
                        Behavior on width {
                          enabled: MotionPolicy.enabled
                          NumberAnimation { duration: Ui.fastMs }
                        }
                        Text {
                          id: networksCapsTitle
                          objectName: "fileManagerNetworksLabel"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "NETWORKS"
                          color: Ui.solid("foreground_1")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: true
                          font.letterSpacing: 1.2
                          textFormat: Text.PlainText
                          opacity: (networksHeaderHover.containsMouse
                            && root.window.networkAvailable ? 0 : 1)
                            * (root.window.networkLoaded && !root.window.networkAvailable ? 0.38 : 0.6)
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                        Text {
                          id: networksActionTitle
                          objectName: "fileManagerNetworksAction"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "Add network drive"
                          color: Ui.solid("accent")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: false
                          font.letterSpacing: 0
                          textFormat: Text.PlainText
                          opacity: networksHeaderHover.containsMouse
                            && root.window.networkAvailable ? 1 : 0
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                      }
                    }
                    MouseArea {
                      id: networksHeaderHover
                      objectName: "fileManagerNetworksAdd"
                      anchors.fill: parent
                      enabled: !root.window.modalActive
                      hoverEnabled: true
                      acceptedButtons: Qt.LeftButton
                      cursorShape: root.window.networkAvailable
                        ? Qt.ArrowCursor : Qt.ForbiddenCursor
                      onWheel: (wheel) => wheel.accepted = false
                      onClicked: root.window._openNetworkAdd()
                    }
                  }

                  Repeater {
                    model: root.window.networkRows
                    delegate: SidebarRow {
                      required property var modelData
                      rowRole: "fileManagerNetworkRow"
                      iconName: root.window._networkRowIcon(modelData)
                      label: String(modelData.label ?? "")
                      path: String(modelData.uri ?? "")
                      tipSide: "top"
                      // Mount state is the styling's only source: the name
                      // turns italic while connected and back when the mount
                      // disappears, without a separate state copy.
                      italic: modelData.mounted === true
                      rowHeight: 36
                      usageRatio: root.window._networkUsageRatio(modelData)
                      usable: root.window.networkAvailable
                      active: root.window._networkUriKey(root.window.focusDir)
                        === root.window._networkUriKey(modelData.uri)
                      tip: String(modelData.uri ?? "")
                      tipLines: [{
                        icon: "link",
                        text: modelData.mounted === true ? "Connected" : "Click to connect"
                      }, {
                        // The same glyph as the dialog's address field.
                        icon: "file-network",
                        text: root.window._networkScheme(modelData.uri).toUpperCase()
                      }]
                      onActivated: root.window._activateNetwork(modelData)
                      onMiddleClicked: if (root.window.networkAvailable)
                        root.window._openInNewTab(modelData.uri, false)
                      onContextMenu: (point) => root.window._openNetworkMenu(modelData, point)
                    }
                  }

                  Item {
                    id: networksPlaceholderSlot
                    // Shown while the inventory is unknown and when it is
                    // known to be empty. The same slot and height in both
                    // states means nothing appears or moves after the reply.
                    visible: root.window.networkNoticeVisible
                    width: parent.width
                    height: networksPlaceholder.height

                    SidebarRow {
                      id: networksPlaceholder
                      objectName: "fileManagerNetworkEmpty"
                      width: parent.width
                      height: 30
                      rowRole: "fileManagerNetworkEmpty"
                      iconName: "ghost"
                      label: root.window.networkNoticeLabel
                      usable: false
                      muted: true
                    }
                  }
                }
              }

              Item {
                id: disksSection
                objectName: "fileManagerDisks"
                width: parent.width
                readonly property bool shown: root.window.prefs.sidebarDisks !== false
                property real fold: shown ? 1 : 0
                height: disksColumn.implicitHeight * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                Column {
                  id: disksColumn
                  width: parent.width
                  spacing: 1
                  FileSidebarHeader {
                    objectName: "fileManagerDevicesHeader"
                    text: "DISKS"
                    hostItem: root.content
                    suppressed: root.window.modalActive
                    onContextMenu: (point) => root.window._openDeviceHeaderMenu(point)
                  }
                  DeviceColumn {
                    devices: root.window.fixedDevices
                    onMoved: (from, to) => root.window._moveDevice(root.window.fixedDevices, from, to)
                  }
                  // One presence value folds the header and its rows together.
                  // Showing and hiding therefore use the same geometry: rows
                  // collapse first (the shared SidebarReorderColumn), then the
                  // section height follows, and a reveal grows it back instead
                  // of flipping `visible` in a single frame.
                  Item {
                    id: removableSection
                    objectName: "fileManagerRemovableDisks"
                    width: parent.width
                    readonly property bool populated: root.window.removableDevices.length > 0
                    property real presence: populated ? 1 : 0
                    // Population at launch is a direct layout, not a movement.
                    property bool _settled: root.window._placesLoaded
                    height: removableColumnBox.implicitHeight * presence
                    opacity: presence
                    clip: true
                    visible: presence > 0.001
                    Behavior on presence {
                      enabled: MotionPolicy.enabled && removableSection._settled
                      NumberAnimation {
                        duration: Ui.normalMs
                        easing.type: Easing.OutCubic
                      }
                    }

                    Column {
                      id: removableColumnBox
                      width: parent.width
                      spacing: 1
                      FileSidebarHeader {
                        text: "REMOVABLE DISKS"
                        headerHeight: 40
                      }
                      DeviceColumn {
                        id: removableColumn
                        devices: root.window.removableDevices
                        onMoved: (from, to) => root.window._moveDevice(root.window.removableDevices, from, to)
                      }
                    }
                  }
                }
              }
            }
          }

        }

        Divider {
          id: sidebarBorder
          objectName: "fileManagerSidebarBorder"
          x: root.window.sidebarRightEdge
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          z: 2
          color: resizerHover.containsMouse || resizerHover.pressed
            ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
          visible: root.window.sidebarDocked && sidebar.visible
        }

        Rectangle {
          id: sidebarResizer
          objectName: "fileManagerSidebarResizer"

          x: root.window.sidebarRightEdge - width / 2
          width: 10
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: sidebar.z + 20
          visible: root.window.sidebarDocked && sidebar.visible
          color: "transparent"
          MouseArea {
            id: resizerHover
            anchors.fill: parent
            enabled: !root.window.modalActive
            hoverEnabled: !root.window.modalActive
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            cursorShape: Qt.SplitHCursor
            onPressed: (mouse) => {
              root.window._sidebarResizePressed = true
              root.window._resizeSceneX = mapToItem(root.content, mouse.x, 0).x
              root.window._resizeStartWidth = sidebar.width
            }
            onPositionChanged: (mouse) => {
              if (!pressed) return
              const x = mapToItem(root.content, mouse.x, 0).x
              root._resizeSidebar(root.window._resizeStartWidth + x - root.window._resizeSceneX)
            }
            onReleased: {
              root.window._sidebarResizePressed = false
              root._commitSidebarWidth()
            }
            onCanceled: root.window._sidebarResizePressed = false
          }

        }

        // The scrollbar is a sibling of the resizer, not a child of the
        // sidebar: z only orders siblings, so inside the clipped panel the
        // resizer still won the last three pixels and a scrollbar drag
        // started a resize. Sitting here puts the thumb above the handle,
        // exactly like the split pane's scrollbars.
        Item {
          objectName: "fileManagerSidebarScrollArea"
          x: root.window.sidebarRightEdge - 4
          anchors.top: parent.top
          anchors.topMargin: Ui.s
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Ui.s
          width: 3
          z: sidebar.z + 21
          visible: (root.window.sidebarDocked || root.panelReveal.overlayOpen)
            && sidebar.visible && sideFlick.contentHeight > sideFlick.height
          ScrollBar {
            objectName: "fileManagerSidebarScroll"
            anchors.fill: parent
            flickable: sideFlick
            thickness: 3
            restingOpacity: 0.35
          }
        }
}
