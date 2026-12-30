pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// A toolbar group divider. The 30px host keeps it on the button row's
// baseline in a plain Row, and the hairline itself is the shared Divider
// primitive turned upright.
Item {
  width: 9
  height: 30
  property bool groupEmpty: false
  visible: !groupEmpty
  Divider {
    anchors.centerIn: parent
    width: 1
    height: 16
    color: Ui.tint("foreground_1", 0.16)
  }
}
