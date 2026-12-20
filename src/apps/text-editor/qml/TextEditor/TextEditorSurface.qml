pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The Text Editor's native window shell. It maps as soon as the facade is
// presented, while the retained content component finishes compiling and
// attaching behind it, so presentation never waits for the editor graph.
AppWindow {
  id: root

  title: "Text Editor"
  width: 1000
  height: 700
  minimumWidth: 640
  minimumHeight: 400
}
