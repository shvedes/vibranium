pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// Standalone stand-in for the shell's Log singleton: the same
// scoped call shapes (Log.info(scope,...), Log.warn(scope,...))
// over console output, which the host forwards to the journal.
QtObject {
  function info(scope) {
    console.log.apply(console, ["INFO", scope].concat(Array.prototype.slice.call(arguments, 1)))
  }
  function warn(scope) {
    console.warn.apply(console, ["WARN", scope].concat(Array.prototype.slice.call(arguments, 1)))
  }
  function error(scope) {
    console.error.apply(console, ["ERROR", scope].concat(Array.prototype.slice.call(arguments, 1)))
  }
  function debug(scope) {
    console.log.apply(console, ["DEBUG", scope].concat(Array.prototype.slice.call(arguments, 1)))
  }
}
