import QtQml
import QtQuick

// Offscreen probe for FileManagerPromptCard: opens a create prompt through
// the real card and verifies the focus/selection helpers the window calls
// reach the shared input field. The fake window is a plain object with the
// intents the card binds; only the prompt-path properties are populated.
Window {
  id: probe
  width: 800
  height: 600
  visible: true

  property string details: ""
  property int failures: 0

  readonly property var stub: ({
    displayPrompt: ({
      kind: "create", title: "New folder", message: "", input: true,
      placeholder: "Name", icon: "folder", sensitive: false,
      lines: [], danger: false, accept: "Create", cancel: "Cancel", busy: false
    }),
    promptReveal: 1,
    promptValue: "untitled folder",
    displayPromptOpen: true,
    closePrompt: null,
    capsOn: false,
    capsToggleRequested: function() {},
    _promptAccept: function() {},
    _dismissPrompt: function() {},
    _openExecutableAsText: function() {},
    _copyPropertiesPath: function() {},
    _resolveFileConflict: function() {},
    _skipFileConflict: function() {},
    _validConflictName: function() { return true },
    _executeExecutable: function() {},
    _setPropertiesExecutable: function() {},
    _devicePropertiesTitleHtml: function() { return "" },
    _deviceHealthStatusLabel: function() { return "" },
    _deviceHealthStatusColor: function() { return "gray" },
    _deviceHealthStatusMessage: function() { return "" },
    _deviceHealthMetricsSource: function() { return [] },
    _deviceHealthMetricText: function() { return "" },
    _deviceHealthRefreshing: false,
    _deviceHealthCanRefresh: function() { return false },
    _refreshDeviceHealth: function() {},
    _deviceHealth: ({ state: "" }),
    _deviceHealthDetailError: "",
    _deviceHealthDetailsLoaded: false,
    _deviceHealthAttributes: [],
    _deviceHealthAttributeTitle: function() { return "" },
    _deviceHealthAttributePrimary: function() { return "" }
  })

  Item { id: holder; anchors.fill: parent }

  function expect(cond, msg) {
    if (cond) return
    failures++
    details += (details === "" ? "" : "; ") + msg
  }

  function findByName(root, name) {
    if (root.objectName === name) return root
    const kids = root.children || []
    for (let i = 0; i < kids.length; i++) {
      const found = findByName(kids[i], name)
      if (found) return found
    }
    return null
  }

  function run() {
    const comp = Qt.createComponent(Qt.resolvedUrl("PromptCard.qml"))
    if (comp.status !== Component.Ready)
      return "FAIL component: " + comp.errorString()
    const content = Qt.createQmlObject(
      'import QtQuick; Item { width: 800; height: 600 }', holder, "content")
    const card = comp.createObject(holder, { window: stub, content: content })
    if (card === null) return "FAIL create: " + comp.errorString()
    probe.requestActivate()
    holder.forceActiveFocus()
    card.focusField()
    const field = findByName(holder, "fileManagerPromptField")
    if (field === null) return "FAIL prompt field not found"
    expect(field.focused, "field did not take active focus")
    expect(field.input.activeFocus, "field input did not take active focus")
    card.selectName(8)
    expect(field.input.selectedText === "untitled",
      "selectName selected '" + field.input.selectedText + "'")
    card.selectAll()
    expect(field.input.selectedText === "untitled folder",
      "selectAll selected '" + field.input.selectedText + "'")
    card.focusCard()
    expect(!field.focused, "focusCard did not move focus off the field")
    return failures === 0 ? "OK" : "FAIL " + details
  }
}
