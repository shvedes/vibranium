pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import DocumentViewer 1.0

// Offscreen behavioral probe for the extracted DocumentViewer dialog
// components. The fake window is a QtObject with typed properties so QML
// bindings re-evaluate exactly as they do against DocumentViewerWindow.
// The probe asserts that every activeDialog state mounts its own card, that
// clearing the dialog unloads it, and that the settings close grace timer
// keeps the settings card alive after settingsOpen flips false.
QtObject {
  id: probe

  property QtObject fakeWin: QtObject {
    property string activeDialog: ""
    property bool settingsOpen: false
    property bool ocrDiagOpen: false
    property bool copyOnSelect: false
    property bool editAnnotHasText: false
    property bool hideTabsOnScroll: false
    property bool rememberLastPage: true
    property bool restoreLastDocument: false
    property bool sidebarVisible: true
    property bool signatureDraftReady: false
    property bool signingSupported: false
    property bool twoPageView: false
    property int pageCount: 0
    property int sigRev: 0
    property int dlgFontSize: 16
    property int dlgSavedIndex: -1
    property string currentPath: ""
    property string defaultFit: "width"
    property string defaultNoteAuthor: ""
    property string dlgAuthor: ""
    property string dlgColor: "#f1ac4b"
    property string dlgKeyCert: ""
    property string dlgKeyError: ""
    property string dlgKeyKey: ""
    property string dlgKeyLocation: ""
    property string dlgKeyPassword: ""
    property string dlgKeyReason: ""
    property string dlgKeySubject: ""
    property string dlgSigKind: "typed"
    property string dlgStyle: "plain"
    property string dlgText: ""
    property string passwordDraft: ""
    property var dlgStrokes: []
    property var signatureLibrary: []
    property var signatureList: []
    property var colorPalette: []
    property var dialogData: ({})
    property var metaDraft: ({})
    property var ocrDiagnostics: ({})
    property var pendingSignatureWidget: ({})
    property var formWidgetOptions: []

    function cancelDialog() {}
    function closeOcrDiagnostics() {}
    function closeSettings() {}
    function confirmAccepted() {}
    function confirmSaveFromPrompt() {}
    function discardPending() {}
    function submitPassword() {}
    function commitTextDialog() {}
    function commitNoteDialog() {}
    function commitEditAnnot() {}
    function deleteEditAnnot() {}
    function deleteNoteEditor() {}
    function commitSignatureDialog() {}
    function clearSignatureDraft() {}
    function sigPickKind(kind) {}
    function sigStrokeStart(u, v) {}
    function sigStrokeMove(u, v) {}
    function sigUndoStroke() {}
    function pickSigningCert() {}
    function pickSigningKey() {}
    function useSavedSignature(index) {}
    function removeSavedSignature(index) {}
    function openSignatureFromSettings(index) {}
    function signatureMatchesCurrent(item) { return false }
    function commitFormDialog() {}
    function setWidgetValueAndClose(value) {}
    function commitProperties() {}
    function setMetaDraft(key, text) {}
    function openOcrDiagnostics() {}
    function closeSettingsDialog() {}
    function setCopyOnSelect(on) {}
    function setDefaultFit(value) {}
    function setTwoPageView(on) {}
    function setHideTabsOnScroll(on) {}
    function setRestoreLastDocument(on) {}
    function setRememberLastPage(on) {}
    function setDefaultNoteAuthor(name) {}
    function setSidebarVisible(on) {}
    function setOcrLanguage(code) {}
    function _refreshOcrDiagnostics() {}
    function _copyOcrDiagReport() {}
    function _ocrLanguages() { return [] }
    function _ocrLanguageLabel() { return "Not available" }
    function _ocrLanguageValue() { return "" }
    function _ocrLanguageEntries() { return [] }
    function _ocrStatusSummary() { return "" }
    function _ocrDiagColor(state) { return "#888888" }
    function _ocrDiagSummaryColor(state) { return "#888888" }
    function _ocrDiagSummaryLabel(state) { return "Unknown" }
    function _ocrDiagCountRows() { return [] }
    function _list(v) { return v !== null && v !== undefined ? v : [] }
    function _deepList(v) { return _list(v) }
    function _fileName(path) { return "" }
    function _annotTypeLabel(type, shape) { return "" }
    function _widgetTypeLabel(type) { return "" }
    function formWidgetIsText() { return false }
    function formWidgetIsChoice() { return false }
    function formWidgetIsToggle() { return false }
    function formWidgetUnsupported() { return false }
    function formWidgetOnValue() { return false }
  }

  function _find(obj, name, out) {
    if (obj.objectName === name) out.push(obj)
    for (const child of obj.children)
      _find(child, name, out)
    return out
  }

  function _count(layer, name) {
    return _find(layer, name, []).length
  }

  function _loaders(obj, out) {
    if (obj.item !== undefined && obj.sourceComponent !== undefined) out.push(obj)
    if (obj.children) {
      for (const child of obj.children) _loaders(child, out)
    }
    return out
  }

  function _loaderWithCard(holder, name) {
    for (const loader of _loaders(holder, [])) {
      if (loader.item && _count(loader.item, name) > 0) return loader
    }
    return null
  }

  function run() {
    const holder = Qt.createQmlObject('
      import QtQuick
      import DocumentViewer 1.0
      Item {
        property QtObject win: null
        DocumentViewerDialogs { anchors.fill: parent; win: parent.win }
      }
    ', probe, "dialogsProbe")
    holder.win = fakeWin

    const failures = []
    const cases = [
      ["password", "documentViewerPasswordCard"],
      ["unsaved", "documentViewerUnsavedCard"],
      ["confirm", "documentViewerConfirmCard"],
      ["error", "documentViewerErrorCard"],
      ["properties", "documentViewerPropertiesCard"],
      ["text", "documentViewerTextCard"],
      ["note", "documentViewerNoteCard"],
      ["noteEdit", "documentViewerNoteCard"],
      ["editAnnot", "documentViewerEditAnnotCard"],
      ["signature", "documentViewerSignatureCard"],
      ["form", "documentViewerFormCard"],
      ["shortcuts", "documentViewerShortcutsCard"]
    ]
    for (const c of cases) {
      fakeWin.activeDialog = c[0]
      const n = _count(holder, c[1])
      if (n !== 1) failures.push(c[0] + " expected 1 card, got " + n)
    }
    fakeWin.activeDialog = ""
    const allCards = [
      "documentViewerPasswordCard", "documentViewerUnsavedCard",
      "documentViewerConfirmCard", "documentViewerErrorCard",
      "documentViewerPropertiesCard", "documentViewerTextCard",
      "documentViewerNoteCard", "documentViewerEditAnnotCard",
      "documentViewerSignatureCard", "documentViewerFormCard",
      "documentViewerShortcutsCard"
    ]
    for (const name of allCards) {
      const n = _count(holder, name)
      if (n !== 0) failures.push(name + " leaked after close: " + n)
    }

    fakeWin.settingsOpen = true
    if (_count(holder, "documentViewerSettingsCard") !== 1)
      failures.push("settings card missing")
    if (_count(holder, "documentViewerSettingsOcrLanguageMenu") !== 1)
      failures.push("shared OCR language dropdown missing")
    fakeWin.activeDialog = "signature"
    if (_count(holder, "documentViewerSignatureCard") !== 1)
      failures.push("signature card missing while settings is open")
    const settingsLoader = _loaderWithCard(holder, "documentViewerSettingsCard")
    const signatureLoader = _loaderWithCard(holder, "documentViewerSignatureCard")
    if (!settingsLoader || !signatureLoader
        || Number(signatureLoader.z) <= Number(settingsLoader.z))
      failures.push("active dialog is not above settings")
    fakeWin.activeDialog = ""
    fakeWin.settingsOpen = false
    if (_count(holder, "documentViewerSettingsCard") !== 1)
      failures.push("settings close grace timer did not keep card alive")

    fakeWin.ocrDiagOpen = true
    if (_count(holder, "documentViewerOcrDiagnosticsCard") !== 1)
      failures.push("OCR diagnostics card missing")
    fakeWin.ocrDiagOpen = false
    if (_count(holder, "documentViewerOcrDiagnosticsCard") !== 0)
      failures.push("OCR diagnostics card leaked after close")

    holder.destroy()
    return failures.length === 0 ? "OK" : "FAIL " + failures.join("; ")
  }
}
