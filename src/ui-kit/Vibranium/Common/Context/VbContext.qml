pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// The injected context every Vibranium.Common consumer reads instead of
// host singletons. The shell assigns its singletons at boot (see
// shell/boot/ContextBinding.qml); apps assign host implementations before
// loading their root QML. The defaults below are inert no-ops so the
// Context module compiles and loads on its own, with no host behind it:
// assigning a real object replaces the stub wholesale.
//
// Member shapes follow the host objects they stand in for:
// theme palette, radii and fonts (color keys, font family)
// motion durations and the reduced-motion flag
// icons name resolution to a url
// appIcons application icon lookup: url(name, fallback, colorKey)
// paths home, config, state, cache and runtime roots
// log scoped logger: at(scope).info/warn/error/debug/trace
// settings read-only view: value(key) and rev
// hyprland read-only view of the compositor settings: value(key), rev
// host screens list, font family and environment lookup
// contextMenu shell-wide open-menu counters: openCount, dialogCount,
// anyOpen, hoverBlocked
// idle deferred execution: run(fn, ticks, priority, label)
// exec run(argv) and detached(argv)
// chooser async file chooser: open(options), cancel(id), busy
QtObject {
  id: root

  property QtObject theme: QtObject {
    // The default palette a host with no theme yet paints from. A real
    // host assigns its theme wholesale, so this table only ever stands
    // in before any host is bound.
    readonly property var _fallbacks: ({
      background_0: "#141414",
      background_1: "#242424",
      background_2: "#393939",
      background_3: "#434343",
      foreground_0: "#dfdfdf",
      foreground_1: "#d5d5d5",
      accent: "#8a8a8a",
      red: "#877070",
      green: "#728872",
      yellow: "#8d8872",
      blue: "#728391",
      cyan: "#728b8d",
      orange: "#8f7d70",
      purple: "#7d7691",
      pink: "#c46e8f",
      white: "#e1cdb7"
    })
    function color(key) {
      const v = _fallbacks[key]
      return v !== undefined ? v : "#000000"
    }
  }
  property QtObject motion: QtObject {
    readonly property bool enabled: true
    function duration(ms) { return ms }
    function scaled(ms) { return ms }
  }
  property QtObject icons: QtObject {
    readonly property bool ready: false
    property var _features: ({})
    function resolve(name) { return "" }
    function url(name) { return "" }
  }
  function iconUrl(name, key, accent, layer, tiers, pixels) {
    // The injected native catalog exposes the physical-size variant.
    // qmllint disable missing-property
    if (typeof root.icons.urlAtSize === "function")
      return root.icons.urlAtSize(name, key, accent, layer, tiers, pixels)
    return root.icons.url(name, key, accent, layer, tiers)
    // qmllint enable missing-property
  }
  property QtObject appIcons: QtObject {
    function url(name, fallback, colorKey) { return "" }
  }
  property QtObject paths: QtObject {
    readonly property string home: ""
    readonly property string config: ""
    readonly property string state: ""
    readonly property string cache: ""
    readonly property string runtime: ""
  }
  property QtObject log: QtObject {
    // One shared no-op scope, so a consumer can call
    // log.at(scope).info(...) before any host logger is assigned.
    readonly property QtObject scope: QtObject {
      function info() {}
      function warn() {}
      function error() {}
      function debug() {}
      function trace() {}
    }
    function at(scopeName) { return scope }
    function info() {}
    function warn() {}
    function error() {}
    function debug() {}
    function trace() {}
  }
  // The standalone host supplies just the two values used by MotionPolicy.
  // qmllint disable unqualified
  readonly property var _standaloneMotion: typeof vbStandaloneMotionSettings === "undefined"
    ? null : vbStandaloneMotionSettings
  // qmllint enable unqualified

  property QtObject settings: QtObject {
    readonly property int rev: 0
    function value(key) {
      return key === "shell.menu.animationSpeed" ? root._standaloneMotion?.animationSpeed : undefined
    }
  }
  property QtObject hyprland: QtObject {
    readonly property int rev: 0
    function value(key) {
      return key === "hypr.animations.enabled" ? root._standaloneMotion?.animationsEnabled : undefined
    }
  }
  property QtObject host: QtObject {
    property var screens: []
    property string fontFamily: "Sans"
    function env(name) { return "" }
  }
  property QtObject contextMenu: QtObject {
    property int openCount: 0
    property int dialogCount: 0
    readonly property bool anyOpen: openCount > 0
    readonly property bool hoverBlocked: openCount + dialogCount > 0
  }
  property QtObject idle: QtObject {
    // The stub runs the callback on the next turn; a real host queues
    // it on its own deferred queue with the requested tick count.
    function run(fn, ticks, priority, label) {
      if (typeof fn !== "function") return false
      Qt.callLater(fn)
      return true
    }
  }
  property QtObject exec: QtObject {
    function run(argv) { return null }
    function detached(argv) { return false }
  }
  property QtObject chooser: QtObject {
    readonly property bool busy: false
    function open(options) { return 0 }
    function cancel(id) {}
  }

  // Optional component-test injection seam (proposal-v5 §4.2). Both are
  // null in production, so consumers reading them fall through to their
  // ordinary bindings with no behavior change. The C++ QML test host
  // injects inert facades/state paths/screen overrides here before product
  // QML is loaded; QML-side tests may instead bind TestHost to them.
  // qmllint disable unqualified
  property QtObject testHost: typeof vbTestHost === "undefined" ? null : vbTestHost
  property QtObject surfaceContext: typeof vbSurfaceContext === "undefined" ? null : vbSurfaceContext
  // qmllint enable unqualified
}
