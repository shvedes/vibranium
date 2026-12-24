pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Music 1.0

LoadMoreCard {
  id: root

  required property YtMusicController controller
  required property var target
  required property string sectionTitle
  property bool shelfHidden: false
  property bool compact: false
  property real tileWidth: root.controller !== null && parent !== null
    ? root.controller.cardWidthForWidth(parent.width) : 168

  objectName: "browseMoreCard"
  label: "Show all"
  iconName: "chevron-right"
  width: root.compact && parent !== null ? Math.min(300, parent.width) : root.tileWidth
  height: root.compact ? 72 : width
  visible: root.controller !== null && !root.shelfHidden
    && String(root.target?.id ?? "") !== ""

  function open() {
    if (!root.visible || !root.enabled) return
    root.controller.openItem({
      kind: String(root.target.kind ?? "page"),
      id: String(root.target.id),
      params: String(root.target.params ?? ""),
      title: root.sectionTitle
    })
  }

  Accessible.role: Accessible.Button
  Accessible.name: root.label
  Accessible.onPressAction: root.open()
  onClicked: root.open()
}
