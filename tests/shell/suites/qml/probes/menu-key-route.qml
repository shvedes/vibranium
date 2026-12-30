import QtQml
import QtQuick
import qs.features.menu

Item {
  id: probe
  width: 1
  height: 1

  property string error: ""
  property bool escaped: false
  property bool editError: false

  property Component routeComponent: Component {
    MenuPanelKeyRoute {}
  }

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  Component.onCompleted: {
    try {
      const panel = Qt.createQmlObject([
        'import QtQml',
        'QtObject {',
        '  property var route: null',
        '  property string mode: "list"',
        '  property bool gridMode: false',
        '  property bool escaped: false',
        '  property bool faded: false',
        '  readonly property var _keyCodes: route ? route._keyCodes : ({})',
        '  readonly property var _keyNames: route ? route._keyNames : ({})',
        '  function keyRouteCtx(event) { return route.keyRouteCtx(event) }',
        '  property QtObject searchField: QtObject {',
        '    property bool focused: false',
        '    function pasteText(text) { return false }',
        '  }',
        '  function currentRow() { return null }',
        '  function focusedRow() { return null }',
        '  function escapeChain() { escaped = true }',
        '  function closeTrailingInfo() {}',
        '  function fadeModeChange(fn) { faded = true; if (typeof fn === "function") fn() }',
        '  function stepCurrent(direction) {}',
        '  function beginStepHold(direction) {}',
        '  function endStepHold() {}',
        '  function moveGridCell(step) {}',
        '  function moveGridRow(step) {}',
        '  function moveSelection(direction, autoRepeat) {}',
        '  function toggleInfoCurrent() {}',
        '  function activateCurrent(shift) {}',
        '}'
      ].join("\n"), probe, "keyRoutePanel")
      const list = Qt.createQmlObject('import QtQml; QtObject { function move() { return false } }', probe, "keyRouteList")
      const grid = Qt.createQmlObject('import QtQml; QtObject { function moveCell() {} function moveRow() {} }', probe, "keyRouteGrid")
      const focusCtrl = Qt.createQmlObject('import QtQml; QtObject { function grabFilter() {} }', probe, "keyRouteFocus")
      const route = routeComponent.createObject(probe, {
        panel: panel, list: list, grid: grid, focusCtrl: focusCtrl,
        searchField: panel.searchField
      })
      panel.route = route
      const event = { key: Qt.Key_Escape, modifiers: 0, text: "", accepted: false, isAutoRepeat: false }
      route.handleKey(event)
      escaped = panel.escaped
      try {
        route.onFieldEdited("")
      } catch (e) {
        editError = true
        error = "" + (e && e.message ? e.message : e)
      }
    } catch (e) {
      error = "" + (e && e.message ? e.message : e)
    }
    kv("error", error)
    kv("escaped", escaped)
    kv("editError", editError)
    console.log("##DONE##")
  }
}
