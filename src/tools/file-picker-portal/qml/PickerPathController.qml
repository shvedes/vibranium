pragma ComponentBehavior: Bound

import QtQuick
import QtQml
import Vibranium.Common.Io 1.0

import "PickerPathLogic.js" as PathLogic

// Path-field and completion state for the portal file picker.
//
// Extracted from FilePickerWindow.qml. One backend `list` request serves the
// dropdown for the folder being typed; generation checks against the window's
// `_loadGen` retire stale completions after navigation, reload or close. The
// window keeps ownership of navigation, notices and focus; this controller
// publishes the draft, query and suggestion rows to the path bar and popup.
QtObject {
  id: root

  required property var window
  required property Item suggestList
  required property Item suggestField

  signal focusView()

  property bool pathPopupOpen: false
  property string pathDraft: ""
  property var pathSuggestions: []
  property bool _completionLoading: false
  property string _completionBase: ""
  property int pathSuggestIndex: -1

  readonly property bool pathSuggestLoading:
    root.pathPopupOpen && root._completionLoading
  readonly property var pathQuery: PathLogic.pathQuery(
    root.pathDraft, root.window.dir, root.window._svc.home, FilePickerModel)
  readonly property string pathBase: root.pathQuery.base
  readonly property string pathPrefix: root.pathQuery.prefix

  function _suggestWheel(wheel) {
    const angle = wheel.angleDelta ?? ({ x: 0, y: 0 })
    const pixel = wheel.pixelDelta ?? ({ x: 0, y: 0 })
    const step = 90
    const dy = Number(angle.y) !== 0 ? (Number(angle.y) / 120) * step
      : Number(pixel.y)
    if (Number.isFinite(dy) && dy !== 0) {
      const maxY = Math.max(0, root.suggestList.contentHeight - root.suggestList.height)
      if (maxY > 0) {
        root.suggestList.contentY = Math.max(0, Math.min(maxY,
          root.suggestList.contentY - dy))
      }
    }
    wheel.accepted = true
  }

  function _scrimWheel(wheel) {
    wheel.accepted = true
  }

  function _openPopup() {
    root.pathDraft = root.window.dir.endsWith("/")
      ? root.window.dir : root.window.dir + "/"
    root.pathSuggestIndex = -1
    root.pathPopupOpen = true
    root.pathSuggestions = []
    root._loadCompletions()
    Qt.callLater(function() {
      if (root.suggestField.visible) root.suggestField.grabFocus()
    })
  }

  function _closePopup() {
    root.pathPopupOpen = false
    root.pathSuggestIndex = -1
    root.pathSuggestions = []
    root.focusView()
  }

  function _loadCompletions() {
    if (!root.pathPopupOpen) return
    const base = root.pathBase
    const prefix = root.pathPrefix.toLowerCase()
    const generation = root.window._loadGen
    root._completionLoading = true
    root._completionBase = base
    root.window._request("list", {
      replaceKey: "pickerCompletion",
      path: base,
      showHidden: true,
      stream: false,
      limit: 500
    }, result => {
      if (!root.pathPopupOpen || generation !== root.window._loadGen) return
      root._completionLoading = false
      if (root.pathBase !== base) {
        root._loadCompletions()
        return
      }
      const current = FilePickerModel.normalizePath(root.window.dir)
      const out = PathLogic.completions(result.entries ?? [], prefix, current,
        FilePickerModel, 12)
      root.pathSuggestions = out
      root.pathSuggestIndex = root.pathSuggestIndex >= 0
        && root.pathSuggestIndex < out.length ? root.pathSuggestIndex : -1
    }, () => {
      if (generation === root.window._loadGen) root._completionLoading = false
    })
  }

  function _pathPicked(path) {
    root._closePopup()
    root.window._navigate(String(path), true)
  }

  function _pathAccept() {
    const picked = root.pathSuggestIndex >= 0
      ? root.pathSuggestions[root.pathSuggestIndex] : null
    if (picked !== null && picked !== undefined) {
      root._pathPicked(picked.path)
      return
    }
    const path = root.window._saveTarget(root.pathDraft)
    root._closePopup()
    if (path !== "") root.window._navigate(path, true)
  }

  function _pathNavKey(key) {
    if (key === Qt.Key_Down || key === Qt.Key_Up) {
      if (root.pathSuggestions.length === 0) return
      const count = root.pathSuggestions.length
      if (root.pathSuggestIndex < 0) {
        root.pathSuggestIndex = key === Qt.Key_Down ? 0 : count - 1
      } else {
        const delta = key === Qt.Key_Down ? 1 : -1
        root.pathSuggestIndex = (root.pathSuggestIndex + delta + count) % count
      }
      return
    }
    if (key === Qt.Key_Tab && root.pathSuggestions.length > 0) {
      if (root.pathSuggestIndex < 0) root.pathSuggestIndex = 0
      const row = root.pathSuggestions[root.pathSuggestIndex]
      if (row) root.pathDraft = row.path + "/"
    }
  }
}
