pragma Singleton

import QtQml

// Load-time version gate for Vibranium.Common consumers. An app root calls
// require with the major and minor it was built against; a major mismatch
// or a required minor newer than this copy provides is a load error, which
// the host turns into an exit. Within one major, additive changes only.
QtObject {
  id: root

  readonly property int major: 1
  readonly property int minor: 0

  function require(moduleName, major, minor) {
    if (major !== root.major)
      throw new Error(moduleName + " needs major " + major
        + ", this copy is " + root.major + "." + root.minor)
    if (minor > root.minor)
      throw new Error(moduleName + " needs minor " + minor
        + ", this copy is " + root.major + "." + root.minor)
    return true
  }
}
