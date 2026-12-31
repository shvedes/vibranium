pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// Inert component-test injection surface (proposal-v5 §4.2).
//
// A C++ host injects a test host through the `vbTestHost` context property
// (read as VbContext.testHost); a QML test can also bind VbContext.testHost
// and VbContext.surfaceContext to this singleton and configure it. Every
// field is empty/null by default, so product code that falls back to its
// ordinary bindings when these are unset behaves identically in production.
//
// statePath / sessionPath   private state/session file paths for components
//                           that otherwise read a C++-injected path property
// screen                    optional QScreen override for screen-attachment
//                           assertions; null leaves Qt's own choice in place
// presentation / bridge / backend
//                           narrow facades replacing C++ context bridges
// facades                   named extra facades for module seams
QtObject {
  id: root

  property string statePath: ""
  property string sessionPath: ""
  property var screen: null
  property var presentation: null
  property var bridge: null
  property var backend: null
  property var facades: ({})

  function facade(name) {
    return root.facades[name] ?? null
  }

  function reset() {
    root.statePath = ""
    root.sessionPath = ""
    root.screen = null
    root.presentation = null
    root.bridge = null
    root.backend = null
    root.facades = ({})
  }
}
