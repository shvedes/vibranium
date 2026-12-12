pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import qs.common
import "DropdownPlace.js" as Place

// A list of choices that unfolds from the control that owns it.
//
// Together with `DropdownField` this is the shell's dropdown: the field is the
// visible trigger, this type is the list, and one list can serve every field on
// a surface. Both are library types with no application knowledge: a host
// declares the entries, the current selection and the accessible name, opens
// the list against a trigger, and handles `activated(entry)`.
//
// PUBLIC INTERFACE
//   entries       Array of entry records, see below. May be replaced while
//                 open; the cursor is re-synced by selection id, never by a
//                 stale index.
//   currentId     The entry in effect. Marked in the list and the row the
//                 cursor starts on. Stable identity: an entry is matched by
//                 `id`, not by position.
//   title         Accessible name for the list, not a painted heading.
//   anchorItem    The control the panel hangs off. Set by `show()`.
//   open          Whether the panel is showing or animating away.
//   show(anchor), close(), toggle(anchor)
//   activated(entry), closed()
//
// LIST CONFIGURATION
//   rowHeight, rowSpacing, padding      the list rhythm (shared defaults)
//   minWidth, maxWidth, maxHeight       panel size bounds
//   edge, gap                           surface inset, distance from trigger
//   listObjectName                      probe/accessibility hook for the list
//
// ENTRY RECORD (all optional except a label)
//   { id: "...", label: "...", detail: "...", icon: "printer",
//     disabled: false, default: false }
// `detail` is secondary text on the label's own line; `icon` names a themed
// glyph; `default` accents that glyph; `disabled` dims the row, refuses
// activation and keeps keyboard navigation off it. Separator records are
// skipped as well.
//
// PLACEMENT
//   Placement is one decision for every instance, owned by DropdownPlace.js:
//   below the trigger while the surface has room for the whole panel, above only
//   when the lower side cannot hold it, and otherwise the roomier side. The
//   panel's height is capped to the chosen side's room, so it scrolls instead
//   of spilling over its own trigger. Cross-axis placement clamps inside the
//   surface. The panel is painted by the surface that declares this type, so it
//   stops at that surface's edge: a plain application window clips its own
//   content, and the shell's popup surfaces cannot attach to one, which is the
//   documented platform restriction. A host that can paint outside its window
//   only has to fill its overlay item to that geometry.
//
// LIFECYCLE
//   The panel is placed on the frame it opens, grows from the trigger's own
//   edge, and fades with the shared motion policy. `open` reports the
//   destination from the first frame, so an interrupted open or close reverses
//   from its live value. Closing always emits `closed()`, including the close
//   that follows an activation. The `id` of an activated entry is handed back
//   untouched; the list does not write the host's selection, so a rejected
//   activation cannot leave a list and its trigger disagreeing.
//
// INPUT
//   Up/Down/Home/End move, Return/Space/Enter commits, Escape/Tab dismisses,
//   and a click anywhere outside the panel dismisses without reaching the
//   surface underneath. Disabled rows refuse the pointer and the keyboard.
//   The list owns focus while open and returns it to the control that opened it
//   when the panel closes, unless the host has already moved focus elsewhere.
Item {
  id: root

  property bool open: false
  // The control the panel hangs off. It may live anywhere in the same window.
  property Item anchorItem: null
  property var entries: []
  property string currentId: ""
  property string title: ""
  property int rowHeight: 34
  property int rowSpacing: 1
  property int padding: Ui.s
  property string listObjectName: "dropdownList"
  property real minWidth: 240
  property real maxWidth: 640
  property real maxHeight: 360
  property int edge: Ui.m
  property int gap: Ui.s

  signal activated(var entry)
  signal closed()

  readonly property int entryCount: root.entries !== null && root.entries !== undefined
    ? root.entries.length : 0

  // The anchor's box in this item's coordinates.
  //
  // Every ancestor on the way to this item is read as well, not just the
  // trigger: mapToItem walks the parent chain internally, and a binding that
  // only reads the trigger does not see a resize that moves the trigger's
  // container without touching the trigger's own x/y. That is how an open
  // panel kept its old place while the window (and the control it belongs to)
  // moved underneath it.
  readonly property var anchorRect: {
    const item = root.anchorItem
    if (item === null || item === undefined) {
      void root.entries
      return ({ x: root.edge, y: root.edge, width: 0, height: 0 })
    }
    for (let node = item; node !== null && node !== undefined; node = node.parent)
      void (node.x + node.y + node.width + node.height)
    const point = item.mapToItem(root, 0, 0)
    return ({
      x: point.x,
      y: point.y,
      width: item.width,
      height: item.height
    })
  }

  readonly property real _desiredHeight: Math.min(
    root.entryCount * root.rowHeight
      + Math.max(0, root.entryCount - 1) * root.rowSpacing
      + 2 * root.padding, root.maxHeight)
  readonly property real _desiredWidth: {
    const fit = Math.max(0, root.width - 2 * root.edge)
    return Math.min(Math.max(root.anchorRect.width, root.minWidth),
      Math.min(root.maxWidth, fit))
  }
  readonly property var _place: Place.place({
    anchor: root.anchorRect,
    bounds: { width: root.width, height: root.height },
    size: { width: root._desiredWidth, height: root._desiredHeight },
    gap: root.gap,
    edge: root.edge,
    minHeight: root.rowHeight + 2 * root.padding
  })
  readonly property real _panelWidth: root._place.width
  readonly property real _panelHeight: root._place.height
  readonly property bool _preferAbove: String(root._place.side) === "top"

  // Scale origin follows the trigger: the left edge when the panel starts at
  // the trigger's left, the right edge when it was pushed in from the window
  // edge. Vertically it is the side the panel unfolds away from.
  readonly property bool _originLeft: Math.abs(root._place.x - root.anchorRect.x)
    <= Math.abs((root._place.x + root._panelWidth)
      - (root.anchorRect.x + root.anchorRect.width))

  // The reveal is its own number so the panel can fade and grow while `open`
  // already reports the destination. Motion off lands the value in the same
  // tick and leaves no half-open frame.
  property real _reveal: root.open ? 1 : 0
  Behavior on _reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  visible: root.open || root._reveal > 0.001

  // The focus owner at the moment the list opened. Restoration is conditional:
  // a host that opens another surface on activation has already moved focus and
  // keeps it.
  property Item _focusReturn: null

  function _window() {
    return root.Window.window
  }

  function _ownsFocus() {
    const window = root._window()
    if (window === null || window === undefined) return true
    const item = window.activeFocusItem
    if (item === null || item === undefined) return true
    for (let node = item; node !== null && node !== undefined; node = node.parent) {
      if (node === root) return true
    }
    return false
  }

  function _restoreFocus() {
    const back = root._focusReturn
    root._focusReturn = null
    if (back === null || back === undefined || !root._ownsFocus()) return
    back.forceActiveFocus()
  }

  function _indexOfCurrent() {
    if (root.currentId === "") return -1
    for (let i = 0; i < root.entryCount; i++) {
      if (String(root.entries[i]?.id ?? "") === root.currentId) return i
    }
    return -1
  }

  function _entryEnabled(index) {
    const entry = root.entries[index]
    return entry !== undefined && entry !== null
      && entry.separator !== true && entry.disabled !== true
  }

  function _firstEnabled(from) {
    for (let step = 0; step < root.entryCount; step++) {
      const index = (from + step + root.entryCount) % root.entryCount
      if (root._entryEnabled(index)) return index
    }
    return -1
  }

  function _syncCurrent() {
    if (root.entryCount === 0) {
      list.currentIndex = -1
      return
    }
    const found = root._indexOfCurrent()
    if (found >= 0 && root._entryEnabled(found)) {
      list.currentIndex = found
      return
    }
    list.currentIndex = root._firstEnabled(found >= 0 ? found + 1 : 0)
  }

  function _focusList() {
    if (!root.open) return
    list.forceActiveFocus()
    if (list.currentIndex >= 0)
      list.positionViewAtIndex(list.currentIndex, ListView.Contain)
  }

  // Open the list against `anchor`. The model, selection and heading are the
  // declarative properties, so a host that keeps them bound gets live updates
  // while the list is open. An empty model never opens and closes a list that
  // an earlier model had opened.
  function show(anchor) {
    if (anchor === null || anchor === undefined) return false
    if (root.entryCount === 0) {
      root.close()
      return false
    }
    root.anchorItem = anchor
    if (root.open) {
      root._syncCurrent()
      Qt.callLater(root._focusList)
      return true
    }
    const window = root._window()
    root._focusReturn = window !== null && window !== undefined
      ? window.activeFocusItem : null
    root.open = true
    return true
  }

  function close() {
    if (!root.open) return
    root.open = false
  }

  function toggle(anchor) {
    if (root.open) root.close()
    else root.show(anchor)
  }

  function _move(delta) {
    if (root.entryCount === 0) return
    let index = list.currentIndex >= 0 ? list.currentIndex : root._indexOfCurrent()
    if (index < 0) index = delta > 0 ? -1 : 0
    for (let step = 0; step < root.entryCount; step++) {
      index = (index + delta + root.entryCount) % root.entryCount
      if (root._entryEnabled(index)) {
        list.currentIndex = index
        list.positionViewAtIndex(index, ListView.Contain)
        return
      }
    }
  }

  function _activate(index) {
    const entry = root.entries[index]
    if (entry === undefined || entry === null || !root._entryEnabled(index)) return
    root.activated(entry)
    root.close()
  }

  onOpenChanged: {
    if (root.open) {
      root._syncCurrent()
      Qt.callLater(root._focusList)
    } else {
      root.closed()
      Qt.callLater(root._restoreFocus)
    }
  }
  onCurrentIdChanged: if (root.open) root._syncCurrent()
  onEntriesChanged: {
    if (!root.open) return
    if (root.entryCount === 0) root.close()
    else root._syncCurrent()
  }

  // The outside-click net sits below the panel and above the surface it
  // covers, so a press anywhere else dismisses without also reaching the
  // control underneath. Wheel events stop here too: scrolling the list must
  // not scroll the configuration pane behind it.
  MouseArea {
    anchors.fill: parent
    enabled: root.open
    acceptedButtons: Qt.AllButtons
    onClicked: root.close()
    onWheel: wheel => { wheel.accepted = true }
  }

  RectangularShadow {
    anchors.fill: panel
    visible: panel.visible
    opacity: panel.opacity
    scale: panel.scale
    transformOrigin: panel.transformOrigin
    radius: RoundingPolicy.radius
    color: "#66000000"
    blur: 10
    spread: 1
    offset: ({ x: 0, y: 2 })
  }

  Rectangle {
    id: panel

    objectName: "dropdownPanel"
    x: root._place.x
    y: root._place.y
    width: root._panelWidth
    height: root._panelHeight
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.2)
    clip: true
    // The fade-out is paint-only: a closing panel must not accept a click on
    // its way out while the surface underneath is already interactive again.
    enabled: root.open
    opacity: root._reveal
    scale: 0.97 + 0.03 * root._reveal
    transformOrigin: root._preferAbove
      ? (root._originLeft ? Item.BottomLeft : Item.BottomRight)
      : (root._originLeft ? Item.TopLeft : Item.TopRight)
    visible: root.visible

    Flickable {
      id: list

      objectName: root.listObjectName
      property int currentIndex: -1
      anchors.fill: parent
      anchors.margins: root.padding
      clip: true
      contentWidth: width
      contentHeight: rowColumn.height
      boundsBehavior: Flickable.StopAtBounds
      focus: root.open
      activeFocusOnTab: false

      // A dropdown's row set is bounded by a capability list or a printer
      // list, so every row is built with the panel. A virtualized list can
      // hold the last row back until the viewport grows, leaving a choice
      // missing on the frame it opens.
      function positionViewAtIndex(index) {
        if (index < 0 || index >= root.entryCount) return
        const top = index * (root.rowHeight + root.rowSpacing)
        if (top < contentY) contentY = top
        else if (top + root.rowHeight > contentY + height)
          contentY = Math.max(0, top + root.rowHeight - height)
        contentY = Math.max(0, Math.min(contentY,
          Math.max(0, contentHeight - height)))
      }

      Accessible.role: Accessible.List
      Accessible.name: root.title

      Keys.onPressed: event => {
        if (event.key === Qt.Key_Down) {
          event.accepted = true
          root._move(1)
        } else if (event.key === Qt.Key_Up) {
          event.accepted = true
          root._move(-1)
        } else if (event.key === Qt.Key_Home) {
          event.accepted = true
          list.currentIndex = -1
          root._move(1)
        } else if (event.key === Qt.Key_End) {
          event.accepted = true
          list.currentIndex = 0
          root._move(-1)
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter
            || event.key === Qt.Key_Space) {
          event.accepted = true
          root._activate(list.currentIndex)
        } else if (event.key === Qt.Key_Escape || event.key === Qt.Key_Tab) {
          event.accepted = true
          root.close()
        }
      }

      Column {
        id: rowColumn

        width: list.width
        spacing: root.rowSpacing

        Repeater {
          model: root.entries

          delegate: Item {
            id: row

            required property var modelData
            required property int index

            readonly property bool disabled: row.modelData.disabled === true
            readonly property bool current: list.currentIndex === row.index
              && root._entryEnabled(row.index)
            readonly property string iconName: String(row.modelData.icon ?? "")
            readonly property string detail: String(row.modelData.detail ?? "")

            width: rowColumn.width
            height: root.rowHeight
            opacity: row.disabled ? 0.42 : 1

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_0", 0.07)
              border.width: 1
              border.color: Ui.solid("background_3")
              visible: row.current || rowHover.containsMouse
            }

            Icon {
              id: entryIcon

              objectName: row.iconName !== "" ? "dropdownEntryIcon" : ""
              visible: row.iconName !== ""
              anchors.left: parent.left
              anchors.leftMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              name: row.iconName
              size: 16
              colorKey: row.modelData.default === true ? "accent" : "foreground_1"
            }

            Icon {
              id: selectedMark

              visible: String(row.modelData.id ?? "") === root.currentId
              anchors.right: parent.right
              anchors.rightMargin: Ui.m
              anchors.verticalCenter: parent.verticalCenter
              name: "check"
              size: 14
              colorKey: "accent"
            }

            Text {
              id: entryLabel

              anchors.left: entryIcon.visible ? entryIcon.right : parent.left
              anchors.leftMargin: entryIcon.visible ? Ui.s : Ui.m
              anchors.verticalCenter: parent.verticalCenter
              // A detail shares the line, so the name keeps a little over
              // half of the row and hands the rest to the status text.
              width: entryDetail.visible
                ? Math.min(implicitWidth, Math.max(0, parent.width * 0.56))
                : Math.max(0, (selectedMark.visible ? selectedMark.left : parent.width)
                  - anchors.leftMargin - (selectedMark.visible ? Ui.s : Ui.m))
              text: String(row.modelData.label ?? "")
              color: row.modelData.default === true
                ? Ui.solid("accent") : Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            Text {
              id: entryDetail

              anchors.left: entryLabel.right
              anchors.leftMargin: visible ? Ui.s : 0
              anchors.right: selectedMark.visible ? selectedMark.left : parent.right
              anchors.rightMargin: selectedMark.visible ? Ui.s : Ui.m
              anchors.verticalCenter: parent.verticalCenter
              visible: row.detail !== ""
              text: row.detail
              color: Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            MouseArea {
              id: rowHover

              anchors.fill: parent
              hoverEnabled: true
              acceptedButtons: row.disabled ? Qt.NoButton : Qt.LeftButton
              cursorShape: row.disabled ? Qt.ForbiddenCursor : Qt.PointingHandCursor
              onEntered: if (!row.disabled) list.currentIndex = row.index
              onClicked: root._activate(row.index)
            }
          }
        }
      }
    }

    ScrollBar {
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      anchors.right: parent.right
      anchors.topMargin: root.padding
      anchors.bottomMargin: root.padding
      flickable: list
      visible: list.contentHeight > list.height
    }
  }
}
