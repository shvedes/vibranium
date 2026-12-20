pragma Singleton

import QtQml

// Version of Vibranium.Common.Context, per the module versioning contract:
// the qmldir carries the same numbers as a vb-version line.
QtObject {
  readonly property int major: 1
  readonly property int minor: 0
}
