pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// One pane's tab strip. It takes tab data and the tab title lookup from its
// owning window and reports activation, closure, additions and focus as
// signals, so the window remains the only owner of navigation state.
Rectangle {
  id: paneTabs
  required property bool modalActive
  required property Item coordinateItem
  required property var titleForTab

  property string namePrefix: "fileManagerTab"
  property var tabRows: []
  property string currentId: ""
  property bool focused: false
  property string pane: "main"
  property string dropTabId: ""
  property string enteringTabId: ""
  property real enterProgress: 1
  property real closingWidth: 0
  property real closingProgress: 0
  property int _knownTabCount: 0

  // The width a chip occupies right now. Creation grows the new chip
  // from zero while the others give up the space; closure holds the
  // removed chip's width as a reserve that collapses. Both cases keep
  // the chips contiguous and inside the pane for every intermediate
  // value, including when the pane width changes mid-transition.
  function tabWidthFor(id) {
    const strip = paneTabList.width
    const count = paneTabs.tabRows.length
    if (count <= 0) return 0
    const reserve = paneTabs.closingWidth * paneTabs.closingProgress
    const available = Math.max(0, strip - reserve)
    if (paneTabs.enteringTabId === "" && reserve <= 0.01)
      return paneTabList.restingTabWidth
    const share = available / count
    if (paneTabs.enteringTabId !== "") {
      const grown = share * Math.max(0, Math.min(1, paneTabs.enterProgress))
      if (String(id) === paneTabs.enteringTabId) return grown
      return Math.max(0, (available - grown) / Math.max(1, count - 1))
    }
    return share
  }

  // Chips are placed by their own bindings rather than by a positioner:
  // Row and ListView lay children out on a later polish pass, which is
  // exactly the one frame in which a chip's x could still trail the
  // width it just took. Summing the live widths in order keeps every
  // chip contiguous on the frame its width changes.
  function tabOffsetFor(index) {
    let offset = 0
    const rows = paneTabs.tabRows
    for (let i = 0; i < index && i < rows.length; i++)
      offset += paneTabs.tabWidthFor(rows[i]?.id ?? "")
    return offset
  }

  function tabRowWidth() {
    return paneTabs.tabOffsetFor(paneTabs.tabRows.length)
  }

  function _startEntering(id) {
    paneTabs.closingWidth = 0
    paneTabs.closingProgress = 0
    paneTabs.enteringTabId = id
    if (id === "" || !MotionPolicy.enabled) {
      paneTabs.enterProgress = 1
      paneTabs.enteringTabId = ""
      return
    }
    paneTabs.enterProgress = 0
    enterAnim.restart()
  }

  function _startClosing(removedWidth, remaining) {
    paneTabs.enteringTabId = ""
    paneTabs.enterProgress = 1
    if (remaining <= 1 || !MotionPolicy.enabled) {
      paneTabs.closingWidth = 0
      paneTabs.closingProgress = 0
      return
    }
    paneTabs.closingWidth = Math.max(0, removedWidth)
    paneTabs.closingProgress = 1
    closeAnim.restart()
  }

  onTabRowsChanged: {
    const count = paneTabs.tabRows.length
    const previous = paneTabs._knownTabCount
    paneTabs._knownTabCount = count
    if (count > previous && previous > 0) {
      const id = String(paneTabs.tabRows[count - 1]?.id ?? "")
      paneTabs._startEntering(id)
      return
    }
    if (count < previous) {
      const removedWidth = paneTabs.closingWidth > 0
        ? paneTabs.closingWidth : paneTabList.width / Math.max(1, previous)
      paneTabs._startClosing(removedWidth, count)
      return
    }
    if (count <= 1) {
      paneTabs.enteringTabId = ""
      paneTabs.enterProgress = 1
      paneTabs.closingWidth = 0
      paneTabs.closingProgress = 0
    }
  }

  NumberAnimation {
    id: enterAnim
    target: paneTabs
    property: "enterProgress"
    from: 0
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
    onFinished: if (paneTabs.enteringTabId !== "") paneTabs.enteringTabId = ""
  }

  NumberAnimation {
    id: closeAnim
    target: paneTabs
    property: "closingProgress"
    from: 1
    to: 0
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
    onFinished: {
      paneTabs.closingWidth = 0
      paneTabs.closingProgress = 0
    }
  }
  signal activated(string id)
  signal closed(string id)
  signal added()
  signal focusRequested()
  objectName: paneTabs.namePrefix + "s"
  clip: true
  color: Ui.solid("background_1")
  TapHandler { onTapped: paneTabs.focusRequested() }

  function tabAtContentPoint(sceneX, sceneY) {
    const p = paneTabList.mapFromItem(paneTabs.coordinateItem, sceneX, sceneY)
    if (p.x < 0 || p.y < 0 || p.x >= paneTabList.width || p.y >= paneTabList.height)
      return null
    // The live delegate owns the hit region: widths differ while a tab
    // is growing in, so a uniform division would miss the chip.
    const child = paneTabRow.childAt(p.x + paneTabList.contentX, p.y)
    const index = child === null ? -1 : Number(child.index ?? -1)
    if (index < 0 || index >= paneTabs.tabRows.length) return null
    const tab = paneTabs.tabRows[index]
    return { pane: paneTabs.pane, id: String(tab.id ?? ""),
      dir: String(tab.dir ?? ""), index: index,
      current: String(tab.id ?? "") === paneTabs.currentId,
      trash: tab.trashOpen === true }
  }

  Flickable {
    id: paneTabList

    anchors.left: parent.left
    anchors.right: paneAddTab.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    clip: true
    interactive: contentWidth > width
    boundsBehavior: Flickable.StopAtBounds
    contentWidth: paneTabRow.width
    contentHeight: height

    // The resting share keeps the minimum readable chip width; every
    // intermediate value comes from tabWidthFor above.
    readonly property real restingTabWidth: paneTabs.tabRows.length <= 1
      ? Math.max(0, width) : Math.max(96, width / paneTabs.tabRows.length)

    // One shared progress per structural change, with every chip's
    // width derived from it. The Row lays the chips out from those live
    // widths in the same frame, so a chip's position can never trail a
    // width the way a delegate view's layout does for one frame. That
    // also keeps a strip which is being resized (split view opening)
    // attached to the current pane width on every frame.

    Item {
      id: paneTabRow
      width: paneTabs.tabRowWidth()
      height: paneTabList.height

      Repeater {
        model: paneTabs.tabRows.length
        delegate: Rectangle {
          id: paneTabChip
          objectName: paneTabs.namePrefix + "Chip"
          required property int index
          readonly property var tabData: paneTabs.tabRows[index] ?? ({})
          readonly property bool current: tabData.id === paneTabs.currentId
          readonly property bool dropTarget: paneTabs.dropTabId !== ""
            && tabData.id === paneTabs.dropTabId
          readonly property bool rootTab: String(tabData.rootPath ?? "") !== ""
          readonly property string title: paneTabs.titleForTab(tabData)

          x: paneTabs.tabOffsetFor(index)
          width: paneTabs.tabWidthFor(tabData.id)
          height: paneTabList.height
          radius: 0
          // Elevation is marked by the folder glyph itself, not by filling
          // the whole chip: a red icon stays legible in focused and
          // background tabs without making the strip look like an alert.
          // Activation is logical immediately; only the elevation
          // fades, so a switch reads as a handover instead of a snap.
          // A Behavior retargets from the current frame, which keeps
          // rapid tab switching (and motion off) correct.
          color: paneTabChip.dropTarget ? Ui.tint("yellow", 0.24)
            : paneTabChip.current ? Ui.tint("foreground_1", 0.1)
            : tabHover.hovered ? Ui.tint("foreground_1", 0.045) : "transparent"
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
          border.width: paneTabChip.dropTarget ? 0 : 1
          border.color: paneTabChip.dropTarget ? Ui.tint("yellow", 0.7)
            : paneTabChip.current ? Ui.tint("foreground_1", 0.16)
            : Ui.tint("foreground_1", 0.06)
          Behavior on border.color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
          HoverHandler { id: tabHover }

          Icon {
            anchors.left: parent.left
            anchors.leftMargin: 10
            anchors.verticalCenter: parent.verticalCenter
            size: 14
            name: paneTabChip.tabData.trashOpen === true ? "trash" : "file-folder"
            colorKey: paneTabChip.rootTab ? "red"
              : paneTabChip.current ? "accent" : "foreground_1"
          }
          Text {
            anchors.left: parent.left
            anchors.leftMargin: 30
            anchors.right: parent.right
            anchors.rightMargin: 32
            anchors.verticalCenter: parent.verticalCenter
            objectName: paneTabs.namePrefix + "Title"
            text: paneTabChip.title
            color: paneTabChip.current ? Ui.solid("foreground_0")
              : Ui.tint("foreground_1", 0.78)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS + 1
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
          MouseArea {
            id: paneTabMouse
            anchors.fill: parent
            enabled: !paneTabs.modalActive
            hoverEnabled: !paneTabs.modalActive
            acceptedButtons: Qt.LeftButton | Qt.MiddleButton
            cursorShape: Qt.ArrowCursor
            onClicked: (mouse) => {
              if (mouse.button === Qt.MiddleButton)
                paneTabs.closed(paneTabChip.tabData.id)
              else
                paneTabs.activated(paneTabChip.tabData.id)
            }
          }
          IconButton {
            anchors.right: parent.right
            anchors.rightMargin: 4
            anchors.verticalCenter: parent.verticalCenter
            objectName: paneTabs.namePrefix + "Close"
            name: "xmark"
            hoverColorKey: "red"
            animationsEnabled: MotionPolicy.enabled
            slotSize: 24
            iconSize: 12
            flat: true
            takesFocus: false
            onClicked: paneTabs.closed(paneTabChip.tabData.id)
          }
        }
      }
    }
  }

  IconButton {
    id: paneAddTab
    objectName: paneTabs.namePrefix + "Add"
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    height: paneTabs.height
    width: height
    glyph: "+"
    slotSize: height
    iconSize: 17
    cornerRadius: 0
    flat: true
    color: paneAddTab.hovered ? Ui.solid("accent") : "transparent"
    glyphColorKey: paneAddTab.hovered ? "background_0" : "foreground_1"
    takesFocus: false
    tipText: "New tab"
    tipSide: "bottom"
    onClicked: paneTabs.added()
  }
  Divider {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
  }
  Rectangle {
    objectName: paneTabs.namePrefix + "Focus"
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    height: 2
    color: Ui.solid("accent")
    opacity: paneTabs.focused ? 1 : 0
    visible: opacity > 0.001
    z: 3
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }
}
