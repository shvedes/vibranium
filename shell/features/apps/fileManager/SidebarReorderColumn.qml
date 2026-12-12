pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The sidebar's reorderable section. The movement model is the shared
// ReorderableColumn; the sidebar keeps its own insertion line, which sits
// between sections rather than inside one.
ReorderableColumn {
  showInsertionLine: false
}
