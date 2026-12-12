pragma ComponentBehavior: Bound

import QtQuick

// The presentation surface the facade owns. The window maps with its
// loading label while the precompiled editor content attaches; content
// properties are supplied at creation so its bindings start consistent.
TextEditorSurface {
  id: root

  required property var app
  readonly property var window: root.contentView
  readonly property Window surface: root

  presented: root.app.visible && !root.app._unloadPending
  contentProperties: ({ controller: root })
  title: root.window?.title ?? "Text Editor"

  onCloseRequested: root.app.close()
  onContentFailed: (message) => root.app.windowFailed(message)
}
