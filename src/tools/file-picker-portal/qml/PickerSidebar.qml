pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Places, bookmarks, networks and disks sidebar for the portal file picker.
//
// Extracted from FilePickerWindow.qml. The window owns all state (places and
// device inventories, hidden/reveal keys, sidebarWidth, compact overlay
// progress); this component renders the panel and routes activation, context
// menus and reordering back through the injected `picker` window. Visible
// object names and the shared FileSidebarRow / FileSidebarReorderColumn
// identities stay intact for the probe and the File Manager parity checks.
Item {
  id: root

  required property var picker

  readonly property Item contentItem: picker.contentItem
  readonly property Item panelItem: panel
  readonly property real panelWidth: panel.width
  readonly property bool panelVisible: panel.visible

  // One reorderable device section. Rows keep the File Manager's uniform
  // 36px height and 2px rhythm, follow the pointer while dragging, and
  // the other rows animate into the gap. Rows are declared through the
  // column's rowContent path, so the shared engine owns the slots, the
  // shift animation and the single accent insertion line.
  component DeviceColumn: FileSidebarReorderColumn {
    id: deviceColumn
    property var devices: []
    rows: devices
    rowHeight: 36
    rowGap: 2
    collapseCheck: row => picker._deviceRemoveKeys[picker._deviceKey(row)] === true

    rowContent: Component {
      Item {
        id: deviceRow

        property int rowIndex: -1
        property var rowData: ({})

        anchors.fill: parent

        FileSidebarRow {
          width: parent.width
          // The row owns its own animated height; overriding it here made
          // hiding a disk collapse instantly while bookmarks glided.
          rowHeight: deviceColumn.rowHeight
          hostItem: picker.contentItem
          suppressed: picker.newFolderOpen || picker.pathPopupOpen
          tallObjectName: "filePickerDeviceRow"
          deviceProgressObjectName: "filePickerDeviceProgress"
          deviceUsageObjectName: "filePickerDeviceUsageBar"
          iconName: String(deviceRow.rowData?.icon ?? "hard-drive")
          label: picker._deviceLabel(deviceRow.rowData)
          path: String(deviceRow.rowData?.path ?? "")
          tipLines: picker._deviceTipLines(deviceRow.rowData)
          tipSide: "top"
          usageRatio: picker._deviceUsageRatio(deviceRow.rowData)
          tall: true
          reorderable: true
          reorderIndex: deviceRow.rowIndex
          busy: picker._deviceBusyKey === picker._deviceKey(deviceRow.rowData)
            || (picker._networkBusyKey !== ""
              && picker._networkBusyKey
                === picker._networkUriKey(deviceRow.rowData?.uri))
          dimmed: picker._deviceHidden(deviceRow.rowData)
          settleInsert: picker._deviceRevealKeys[picker._deviceKey(deviceRow.rowData)] === true
          settleRemove: picker._deviceRemoveKeys[picker._deviceKey(deviceRow.rowData)] === true
          recentMount: String(deviceRow.rowData?.device ?? "") === picker._recentMountDevice
          active: deviceRow.rowData?.mounted !== false
            && picker.dir === deviceRow.rowData?.path
          onActivated: picker._activateDevice(deviceRow.rowData)
          onContextMenu: (point) => picker._openDeviceMenu(deviceRow.rowData, point)
          onReorderBegin: (at, sceneY) => deviceColumn.beginDrag(at, sceneY)
          onReorderDrag: (at, sceneY) => deviceColumn.updateDrag(sceneY)
          onReorderDrop: (at, sceneY) => {
            deviceColumn.updateDrag(sceneY)
            deviceColumn.endDrag()
          }
          onReorderCancel: deviceColumn.cancelDrag()
        }
      }
    }
  }

  Rectangle {
    id: panel
    objectName: "filePickerSidebar"

    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: picker._svc.prefs.bookmarksOpen ? picker.sidebarWidth : 0
    visible: width > 0.5 && (!picker.compactLayout || picker._overlayReveal > 0.001)
    z: picker.compactLayout ? 40 : 0
    clip: true
    color: Ui.solid("background_1")
    transform: Translate {
      x: picker.compactLayout ? -picker.sidebarWidth * (1 - picker._overlayReveal) : 0
    }
    HoverHandler {
      onHoveredChanged: {
        picker._panelHovered = hovered
        picker._reconcileOverlay()
      }
    }
    // While the compact overlay is open the panel owns the wheel, even
    // when its column has nothing left to scroll: without this the
    // listing underneath jumped whenever the pointer happened to rest
    // on a non-scrolling part of the panel.
    WheelHandler {
      enabled: picker.compactLayout && picker._overlayOpen
      onWheel: (wheel) => wheel.accepted = true
    }

    Behavior on width {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 1
      color: Ui.tint("foreground_1", 0.1)
    }

    Flickable {
      id: placesFlick
      anchors.fill: parent
      anchors.margins: Ui.s
      contentWidth: width
      contentHeight: sideColumn.height
      clip: true
      boundsBehavior: Flickable.StopAtBounds

      TapHandler { onTapped: picker._focusView() }

      Column {
        id: sideColumn
        width: placesFlick.width
        spacing: 1

        Item {
          id: placesSection
          objectName: "filePickerPlaces"
          width: parent.width
          height: placesColumn.implicitHeight

          Column {
            id: placesColumn
            width: parent.width
            spacing: 1

            FileSidebarHeader { text: "PLACES" }

            Repeater {
              model: picker.places
              delegate: FileSidebarRow {
                required property var modelData
                rowRole: "filePickerPlaceRow"
                hostItem: picker.contentItem
                suppressed: picker.newFolderOpen || picker.pathPopupOpen
                iconName: modelData.icon
                label: modelData.label
                path: modelData.path
                active: picker.dir === modelData.path
                usable: true
                onActivated: {
                  picker._focusView()
                  picker._navigate(modelData.path, true)
                }
                onContextMenu: (point) => picker._openPlaceMenu(modelData, point)
              }
            }
            Item { width: parent.width; height: 4 }
          }
        }

        FileSidebarHeader {
          text: "BOOKMARKS"
          hostItem: picker.contentItem
        }

        FileBookmarkColumn {
          objectName: "filePickerBookmarkColumn"
          rows: picker.bookmarkedRows
          currentPath: picker.dir
          rowRole: "filePickerBookmarkRow"
          bookmarksReady: picker._svc.bookmarksReady
          hostItem: picker.contentItem
          suppressed: picker.newFolderOpen || picker.pathPopupOpen
          onActivated: (path) => {
            picker._focusView()
            picker._navigate(path, true)
          }
          onStarClicked: (path) => picker._svc.removeBookmark(path)
          onContextMenu: (row, point) => picker._openBookmarkMenu(row, point)
          onMoved: (from, to) => picker._moveVisibleBookmark(from, to)
        }

        Item {
          id: networksSection
          objectName: "filePickerNetworks"
          width: parent.width
          height: networksColumn.implicitHeight

          Column {
            id: networksColumn
            width: parent.width
            spacing: 2

            Item {
              id: pickerNetworksHeader
              objectName: "filePickerNetworksHeader"
              width: parent.width
              height: 36
              Row {
                anchors.left: parent.left
                anchors.leftMargin: Ui.s
                anchors.verticalCenter: parent.verticalCenter
                spacing: 7
                Item {
                  id: pickerNetworksTitleSwap
                  anchors.verticalCenter: parent.verticalCenter
                  width: Math.max(pickerNetworksCapsTitle.implicitWidth,
                    pickerNetworksActionTitle.implicitWidth)
                  height: Math.max(pickerNetworksCapsTitle.implicitHeight,
                    pickerNetworksActionTitle.implicitHeight)
                  Behavior on width {
                    enabled: MotionPolicy.enabled
                    NumberAnimation { duration: Ui.fastMs }
                  }
                  Text {
                    id: pickerNetworksCapsTitle
                    objectName: "filePickerNetworksLabel"
                    anchors.verticalCenter: parent.verticalCenter
                    text: "NETWORKS"
                    color: Ui.solid("foreground_1")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: true
                    font.letterSpacing: 1.2
                    textFormat: Text.PlainText
                    opacity: (pickerNetworksHeaderHover.containsMouse
                      && picker._networkAvailable ? 0 : 1)
                      * (picker._networkLoaded && !picker._networkAvailable ? 0.38 : 0.6)
                    Behavior on opacity {
                      enabled: MotionPolicy.enabled
                      NumberAnimation { duration: Ui.fastMs }
                    }
                  }
                  Text {
                    id: pickerNetworksActionTitle
                    objectName: "filePickerNetworksAction"
                    anchors.verticalCenter: parent.verticalCenter
                    text: "Add network drive"
                    color: Ui.solid("accent")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: false
                    font.letterSpacing: 0
                    textFormat: Text.PlainText
                    opacity: pickerNetworksHeaderHover.containsMouse
                      && picker._networkAvailable ? 1 : 0
                    Behavior on opacity {
                      enabled: MotionPolicy.enabled
                      NumberAnimation { duration: Ui.fastMs }
                    }
                  }
                }
              }
              MouseArea {
                id: pickerNetworksHeaderHover
                objectName: "filePickerNetworksAdd"
                anchors.fill: parent
                enabled: !(picker.newFolderOpen || picker.pathPopupOpen)
                hoverEnabled: true
                acceptedButtons: Qt.LeftButton | Qt.RightButton
                cursorShape: picker._networkAvailable
                  ? Qt.ArrowCursor : Qt.ForbiddenCursor
                onWheel: (wheel) => wheel.accepted = false
                onClicked: (mouse) => {
                  if (mouse.button === Qt.RightButton) {
                    picker._openNetworkHeaderMenu(mapToItem(picker.contentItem, mouse.x, mouse.y))
                    return
                  }
                  picker._openNetworkAdd()
                }
              }
            }

            Repeater {
              model: picker.networkRows
              delegate: FileSidebarRow {
                required property var modelData
                rowRole: "filePickerNetworkRow"
                hostItem: picker.contentItem
                suppressed: picker.newFolderOpen || picker.pathPopupOpen
                iconName: picker._networkRowIcon(modelData)
                label: String(modelData.label ?? "")
                path: String(modelData.uri ?? "")
                tipSide: "top"
                italic: modelData.mounted === true
                rowHeight: 36
                usageRatio: picker._networkUsageRatio(modelData)
                usable: picker._networkAvailable
                busy: picker._networkBusyKey !== ""
                  && picker._networkBusyKey === picker._networkUriKey(modelData.uri)
                active: modelData.mounted === true
                  && String(modelData.fusePath ?? "") !== ""
                  && (picker.dir === String(modelData.fusePath)
                    || picker.dir.startsWith(String(modelData.fusePath) + "/"))
                tip: String(modelData.uri ?? "")
                tipLines: [{
                  icon: "link",
                  text: modelData.mounted === true ? "Connected" : "Click to connect"
                }, {
                  icon: "file-network",
                  text: picker._networkScheme(modelData.uri).toUpperCase()
                }]
                onActivated: picker._activateNetwork(modelData)
                onContextMenu: (point) => picker._openNetworkMenu(modelData, point)
              }
            }

            Item {
              id: pickerNetworksPlaceholderSlot
              visible: picker.networkRows.length === 0
              width: parent.width
              height: pickerNetworksPlaceholder.height

              FileSidebarRow {
                id: pickerNetworksPlaceholder
                objectName: "filePickerNetworkEmpty"
                width: parent.width
                height: 30
                rowRole: "filePickerNetworkEmpty"
                iconName: "ghost"
                label: picker._networkLoaded ? "No known networks" : "Reading networks..."
                usable: false
                muted: true
              }
            }
          }
        }

        Item {
          id: disksSection
          objectName: "filePickerDisks"
          width: parent.width
          height: disksColumn.implicitHeight

          Column {
            id: disksColumn
            width: parent.width
            spacing: 1

            FileSidebarHeader {
              objectName: "filePickerDevicesHeader"
              text: "DISKS"
              hostItem: picker.contentItem
              suppressed: picker.newFolderOpen || picker.pathPopupOpen
              onContextMenu: (point) => picker._openDeviceHeaderMenu(point)
            }

            DeviceColumn {
              id: fixedDeviceColumn
              objectName: "filePickerFixedDeviceColumn"
              devices: picker.fixedDevices
              onMoved: (from, to) => picker._moveDevice(picker.fixedDevices, from, to)
            }

            Item {
              id: removableSection
              objectName: "filePickerRemovableDisks"
              width: parent.width
              readonly property bool populated: picker.removableDevices.length > 0
              property real presence: populated ? 1 : 0
              property bool _settled: picker._devicesLoaded
              height: removableColumnBox.implicitHeight * presence
              opacity: presence
              clip: true
              visible: presence > 0.001
              Behavior on presence {
                enabled: MotionPolicy.enabled && removableSection._settled
                NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
              }

              Column {
                id: removableColumnBox
                width: parent.width
                spacing: 1

                FileSidebarHeader {
                  text: "REMOVABLE DISKS"
                  headerHeight: 40
                  hostItem: picker.contentItem
                }

                DeviceColumn {
                  id: removableColumn
                  objectName: "filePickerRemovableDeviceColumn"
                  devices: picker.removableDevices
                  onMoved: (from, to) => picker._moveDevice(picker.removableDevices, from, to)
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
    objectName: "filePickerSidebarBorder"
    x: panel.width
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
    visible: panel.width > 0.5 && !picker.compactLayout
  }

  Item {
    objectName: "filePickerLeftOverlayTrigger"
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 24
    z: 39
    visible: picker.compactLayout && picker._sidebarRequested && !picker._overlayOpen

    HoverHandler {
      id: leftEdgeHover
      onHoveredChanged: {
        picker._edgeHovered = hovered
        if (!hovered) picker._overlayBlocked = false
        picker._reconcileOverlay()
      }
    }
  }

  Rectangle {
    id: sidebarResizer
    objectName: "filePickerSidebarResizer"

    x: panel.width - width / 2
    width: 10
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    z: panel.z + 20
    visible: panel.width > 0.5 && !picker.compactLayout
    color: "transparent"

    MouseArea {
      id: resizerHover
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton
      preventStealing: true
      cursorShape: Qt.SplitHCursor
      onPressed: (mouse) => {
        picker._resizeSceneX = mapToItem(picker.contentItem, mouse.x, 0).x
        picker._resizeStartWidth = panel.width
      }
      onPositionChanged: (mouse) => {
        if (!pressed) return
        const x = mapToItem(picker.contentItem, mouse.x, 0).x
        picker._resizeSidebar(picker._resizeStartWidth + x - picker._resizeSceneX)
      }
      onReleased: picker._commitSidebarWidth()
      onCanceled: picker._commitSidebarWidth()
    }
  }

  // The scrollbar is a sibling of the resizer, not a child of the
  // sidebar: z only orders siblings, so inside the clipped panel the
  // resizer still won the last three pixels and a scrollbar drag
  // started a resize. Sitting here puts the thumb above the handle,
  // exactly like the File Manager's panel.
  Item {
    objectName: "filePickerSidebarScrollArea"
    x: panel.width - 4
    anchors.top: parent.top
    anchors.topMargin: Ui.s
    anchors.bottom: parent.bottom
    anchors.bottomMargin: Ui.s
    width: 3
    z: panel.z + 21
    visible: panel.visible
      && placesFlick.contentHeight > placesFlick.height
    ScrollBar {
      objectName: "filePickerSidebarScroll"
      anchors.fill: parent
      flickable: placesFlick
      thickness: 3
      restingOpacity: 0.35
    }
  }
}
