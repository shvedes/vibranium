pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// One cell of the conventional List view's column flow, shared by the
// File Manager and the File Picker: an inset body carrying the picked /
// hover / drop-target wash, the row artwork, and the name slot. The
// details columns belong to the details delegates, not to this row.
// The caller owns the model index, the selection lookup, thumbnail
// policy, the entry's ink and glyph, and every action; this owns only
// how the cell paints and reports pointer input at its local
// coordinates for the caller to map into its surface.
//
// Application state enters by composition, not by flag props:
// labelContent replaces the plain name label (rename editor,
// search-match highlight,...). Its root is given
// the label column's width; its height is read
// back for the column, so the slot sizes itself.
// subLabelContent an optional second line under the name (the
// File Manager's search parent path).
// signals clickedAt / doubleClickedAt report button input
// in this item's coordinates; acceptedButtons and
// cursorShape say which buttons this surface takes
// here (the rest belong to the surface's own
// rubber-band/drag overlay). contextMenuAt(x, y) is
// kept for the right-button-only caller.
Rectangle {
  id: root

  required property var entry
  required property var engine
  // Zoom-derived sizes (see FileListLayout.rowIconSize /.viewFont):
  // there is no neutral constant, so the caller passes its pane's
  // current values explicitly.
  required property int iconSize
  required property int fontSize
  property int zoom: 0
  property bool picked: false
  property bool dimmed: false
  // A folder row currently under an external drag: its wash and border
  // win over the picked wash, like the icons-grid cell.
  property bool dropTarget: false
  // Per-entry staged-ink opacity for the artwork only; the label's ink
  // is the caller's own slot concern when it supplies one.
  property real artworkOpacity: 1
  property bool thumbnailsActive: true
  property bool thumbnailsPaused: false
  property bool kindEnabled: true
  property int remoteMaxBytes: 0
  property int localMaxBytes: -1
  property string iconName: ""
  property string iconColorKey: "foreground_1"
  property string bodyObjectName: ""
  property string thumbnailObjectName: ""
  // Status color keys painted as a slim segmented line in the leading
  // gutter. Empty by default, so the picker's rows stay unchanged.
  property var signColors: []

  // App-supplied name presentation; null keeps the plain name label.
  property Component labelContent: null
  // App-supplied second line; null occupies no height.
  property Component subLabelContent: null

  // The loaded slot roots, typed as Item (which a slot root is) so the
  // column height reads stay on the Item surface.
  readonly property Item _labelSlotItem: labelLoader.item as Item
  readonly property Item _subLabelSlotItem: subLabelLoader.item as Item

  // Pointer contract: which buttons this row answers for, and whether
  // it answers at all (a modal surface disables its rows so the input
  // falls through to the surface overlay). Defaults are the
  // right-button-only picker row; the File Manager's split pane takes
  // left/middle here instead.
  property int acceptedButtons: Qt.RightButton
  property int cursorShape: Qt.ArrowCursor
  property bool hoverEnabled: true

  // Local (x, y, button) of a click / double-click, in this item's
  // coordinates. contextMenuAt(x, y) is the right-click subset, kept
  // for callers that only ever take the context menu here.
  signal clickedAt(real x, real y, int button)
  signal doubleClickedAt(real x, real y, int button)
  signal contextMenuAt(real x, real y)

  color: "transparent"

  Rectangle {
    id: body

    objectName: root.bodyObjectName
    anchors.fill: parent
    anchors.margins: 2
    radius: RoundingPolicy.radius
    color: root.dropTarget ? Ui.tint("accent", 0.22)
      : root.picked ? Ui.tint("accent", 0.16)
      : hoverArea.containsMouse ? Ui.tint("accent", 0.07) : "transparent"
    border.width: root.dropTarget || root.picked ? 1 : 0
    border.color: root.dropTarget ? Ui.tint("accent", 0.8)
      : Ui.tint("accent", 0.5)

    Row {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: Ui.s
      anchors.rightMargin: Ui.s
      anchors.verticalCenter: parent.verticalCenter
      spacing: Ui.s
      opacity: root.dimmed ? 0.7 : 1

      FileRowArtwork {
        anchors.verticalCenter: parent.verticalCenter
        entry: root.entry
        iconSize: root.iconSize
        zoom: root.zoom
        thumbnailsActive: root.thumbnailsActive
        thumbnailsPaused: root.thumbnailsPaused
        viewMode: "list"
        kindEnabled: root.kindEnabled
        engine: root.engine
        remoteMaxBytes: root.remoteMaxBytes
        localMaxBytes: root.localMaxBytes
        iconName: root.iconName
        iconColorKey: root.iconColorKey
        thumbnailObjectName: root.thumbnailObjectName
        opacity: root.artworkOpacity
      }

      Column {
        width: Math.max(0, parent.width - root.iconSize - Ui.s)
        anchors.verticalCenter: parent.verticalCenter
        spacing: 0

        Loader {
          id: labelLoader

          sourceComponent: root.labelContent
          active: root.labelContent !== null
          width: parent.width
          // The slot sizes itself: its root carries an explicit height
          // (or an implicit one, for a bare Text), read back here. The
          // typed alias keeps the read on Item, which the slot root is.
          height: root._labelSlotItem
            ? (root._labelSlotItem.height > 0 ? root._labelSlotItem.height
              : root._labelSlotItem.implicitHeight) : 0
        }

        Text {
          id: labelText

          visible: labelLoader.item === null
          width: parent.width
          text: root.entry?.name ?? ""
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: root.fontSize
          font.italic: root.entry?.isSymlink === true
          elide: Text.ElideMiddle
          textFormat: Text.PlainText
        }

        Loader {
          id: subLabelLoader

          sourceComponent: root.subLabelContent
          active: root.subLabelContent !== null
          width: parent.width
          // An invisible slot (its root hides itself when its line has
          // nothing to say) occupies no height, exactly as an
          // invisible Text in the column did.
          height: active && root._subLabelSlotItem && root._subLabelSlotItem.visible
            ? (root._subLabelSlotItem.height > 0 ? root._subLabelSlotItem.height
              : root._subLabelSlotItem.implicitHeight) : 0
        }
      }
    }

    Item {
      id: signBar

      visible: root.signColors.length > 0
      anchors.left: parent.left
      anchors.leftMargin: 4
      anchors.verticalCenter: parent.verticalCenter
      width: 2
      height: Math.max(10, Math.min(parent.height - 8, parent.height * 0.52))
      opacity: root.artworkOpacity * (root.dimmed ? 0.7 : 1)

      Repeater {
        model: root.signColors

        Rectangle {
          required property int index
          required property var modelData

          readonly property int count: root.signColors.length
          readonly property real gap: count > 1 ? 1 : 0

          width: signBar.width
          height: Math.max(1, (signBar.height - gap * (count - 1)) / count)
          y: index * (height + gap)
          radius: width / 2
          color: modelData
        }
      }
    }
  }

  MouseArea {
    id: hoverArea

    anchors.fill: parent
    enabled: root.hoverEnabled
    hoverEnabled: root.hoverEnabled
    acceptedButtons: root.acceptedButtons
    cursorShape: root.cursorShape
    onClicked: (mouse) => {
      root.clickedAt(mouse.x, mouse.y, mouse.button)
      if (mouse.button === Qt.RightButton)
        root.contextMenuAt(mouse.x, mouse.y)
    }
    onDoubleClicked: (mouse) => {
      root.doubleClickedAt(mouse.x, mouse.y, mouse.button)
    }
  }
}
