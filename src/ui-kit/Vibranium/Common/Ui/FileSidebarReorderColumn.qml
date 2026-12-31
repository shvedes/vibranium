pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The sidebar's reorderable section. The movement model is the shared
// ReorderableColumn; sidebar sections use its declarative rowContent path,
// whose shared insertion line (reorderInsertionLine) shows while dragging
// without this flag, so no section draws a line of its own.
ReorderableColumn {
  showInsertionLine: false
}
