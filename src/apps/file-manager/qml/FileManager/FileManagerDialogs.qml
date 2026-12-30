pragma ComponentBehavior: Bound

// Dialog overlays for the File Manager window: the bookmark editor, network
// editor, settings card and its dropdown, diagnostics, archive, shred, mount
// point, Open with picker and the cold-loaded bulk rename and print surfaces.
// The window is the single owner of every dialog fact (_activeDialog, drafts,
// reveal values, print status and preferences); this component renders the
// overlays and routes every activation, submission and close back through
// `window`. Aliases keep the dialog handles addressable from window logic.
import QtQuick
import Vibranium.Common.Ui 1.0
import "FileManagerNetworkProtocols.js" as NetworkProtocols

Item {
  id: root

  required property var window

  anchors.fill: parent

  readonly property alias bookmarkEditor: bookmarkEditorItem
  readonly property alias networkEditor: networkEditorItem
  readonly property alias settingsDialog: settingsDialogItem
  readonly property alias emptyDoubleClickDropdown: emptyDoubleClickMenu
  readonly property alias diagnosticsDialog: diagnosticsDialogItem
  readonly property alias archiveDialog: archiveDialogItem
  readonly property alias shredDialog: shredDialogItem
  readonly property alias mountPointDialog: mountPointDialogItem
  readonly property alias openWithPicker: openWithPickerItem
  readonly property alias bulkRenameLoader: bulkRenameLoaderItem
  readonly property alias printDialogLoader: printDialogLoaderItem

  // --------------------------------------------------------- bookmark editor
  FileManagerBookmarkEditor {
    id: bookmarkEditorItem
    opened: root.window.bookmarkEditOpen
    reveal: root.window.bookmarkEditReveal
    pathText: root.window.bookmarkEditPath
    labelText: root.window.bookmarkEditLabel
    errorText: root.window.bookmarkEditError
    pathInvalid: root.window._bookmarkPathInvalid(root.window.bookmarkEditPath)
    onPathEdited: (text) => {
      root.window.bookmarkEditPath = text
      root.window.bookmarkEditError = ""
    }
    onLabelEdited: (text) => {
      root.window.bookmarkEditLabel = text
      root.window.bookmarkEditError = ""
    }
    onSubmitted: root.window._submitBookmarkEditor()
    onClosed: root.window._closeBookmarkEditor()
  }

  // ---------------------------------------------------------- network dialog
  FileManagerNetworkDialog {
    id: networkEditorItem
    opened: root.window.networkDialogOpen
    reveal: root.window.networkDialogReveal
    mode: root.window.networkDialogMode
    titleText: root.window.networkDialogMode === "add" ? "Add Network Drive"
      : root.window.networkDialogMode === "edit" ? "Edit"
      : "Connect to " + root.window._locationName(root.window.networkDraftUri)
    errorText: root.window.networkDialogError
    labelText: root.window.networkDraftLabel
    uriText: root.window.networkDraftUri
    usernameText: root.window.networkDraftUsername
    passwordText: root.window.networkDraftPassword
    exampleText: NetworkProtocols.exampleAt(root.window._networkExampleIndex)
    addressInvalid: root.window._networkAddressInvalid(root.window.networkDraftUri)
    addressValid: root.window._isRemoteUri(root.window.networkDraftUri)
    capsOn: root.window.capsOn
    onLabelEdited: (text) => { root.window.networkDraftLabel = text }
    onUriEdited: (text) => { root.window.networkDraftUri = text }
    onUsernameEdited: (text) => { root.window.networkDraftUsername = text }
    onPasswordEdited: (text) => { root.window.networkDraftPassword = text }
    onSubmitted: root.window._submitNetworkDialog()
    onClosed: root.window._closeNetworkDialog()
    onCapsToggleRequested: root.window.capsToggleRequested()
  }

  // --------------------------------------------------------------- settings
  FileManagerSettingsDialog {
    id: settingsDialogItem
    opened: root.window.settingsOpen
    prefs: root.window.prefs
    focusShowHidden: root.window.focusShowHidden
    thumbnailCacheBytes: root.window.thumbnailCacheBytes
    thumbnailCacheBusy: root.window.thumbnailCacheBusy
    settingsStartupPath: root.window.settingsStartupPath
    emptyDoubleClickLabel: root.window._emptyDoubleClickLabel(root.window.prefs.emptyDoubleClick)
    emptyDoubleClickDropdown: emptyDoubleClickMenu
    setPref: (key, value) => root.window.controller.app.setPref(key, value)
    persistSession: root.window.persistSession
    onOpenDiagnosticsRequested: root.window._openDiagnostics()
    onClearThumbnailCacheRequested: root.window._clearThumbnailCache()
    onHiddenShownRequested: (checked) => root.window._setHiddenShown(checked)
    onSidebarOpenRequested: (checked) => root.window._setSidebarOpen(checked)
    onStartupModeRequested: (mode) => root.window._setStartupMode(mode)
    onStartupPathEdited: (text) => {
      root.window.settingsStartupPath = text
      root.window._commitStartupPath()
    }
    onPickStartupFolderRequested: root.window._pickStartupFolder()
    onLocalMaxEdited: root.window._localMaxDirty = true
    onLocalMaxCommitted: root.window._commitLocalMaxMiB()
    onLocalMaxStepped: (direction) => root.window._stepLocalMaxMiB(direction)
    onLocalMaxEscaped: {
      root.window._localMaxDirty = false
      root.window._focusView()
    }
    onRemoteMaxEdited: root.window._remoteMaxDirty = true
    onRemoteMaxCommitted: root.window._commitRemoteMaxMiB()
    onRemoteMaxStepped: (direction) => root.window._stepRemoteMaxMiB(direction)
    onRemoteMaxEscaped: {
      root.window._remoteMaxDirty = false
      root.window._focusView()
    }
    onCloseRequested: root.window._closeSettings()
  }

  // Shared list for the empty-space double-click setting. It sits above
  // the settings card and anchors to the field that opened it.
  Dropdown {
    id: emptyDoubleClickMenu
    objectName: "fileManagerSettingsEmptyDoubleClickMenu"
    anchors.fill: parent
    z: 92
    fitAnchor: true
    title: "Double-click on empty space"
    entries: root.window._emptyDoubleClickEntries()
    currentId: String(root.window.prefs.emptyDoubleClick ?? "selectAll")
    onActivated: entry => {
      root.window.controller.app.setPref("emptyDoubleClick",
        String(entry?.id ?? "selectAll"))
    }
  }

  // ------------------------------------------------------------ diagnostics
  FileManagerDiagnosticsDialog {
    id: diagnosticsDialogItem
    reveal: root.window.diagnosticsReveal
    loading: root.window.diagnosticsLoading
    summary: root.window.diagnosticsSummary
    groups: root.window.diagnosticsGroups
    daemonCount: root.window.diagnosticsDaemons.length
    onCloseRequested: root.window._closeDiagnostics()
    onRecheckRequested: root.window._recheckDiagnostics()
    onCopyRequested: root.window._copyDiagnosticsReport()
  }

  FileManagerArchiveDialog {
    id: archiveDialogItem
    anchors.fill: parent
    z: 92
    onOpenedChanged: if (opened) root.window._beginDialog("archive")
    formats: FileManagerBackend.archiveCapabilities?.formats ?? []
    lastFormat: root.window.controller.app.prefs.lastArchiveFormat
    formatLevels: root.window.controller.app.prefs.archiveLevels
    capsOn: root.window.capsOn
    onCheckFolder: (path, respond) => root.window._request("archiveAccess",
      { destination: path, replaceKey: "archive-folder-access" },
      () => respond(""), error => respond(error.message ?? "Could not check the destination folder."))
    onFormatChosen: formatId => root.window.controller.app.setPref("lastArchiveFormat", formatId)
    onLevelChosen: (formatId, level) => {
      const levels = Object.assign({}, root.window.controller.app.prefs.archiveLevels)
      levels[formatId] = level
      root.window.controller.app.setPref("archiveLevels", levels)
    }
    onSubmitted: (job, args) => {
      if (job.command === "archiveCompress") {
        root.window.controller.app.setPref("lastArchiveFormat", args.format)
        if (args.level !== undefined) {
          const levels = Object.assign({}, root.window.controller.app.prefs.archiveLevels)
          levels[args.format] = args.level
          root.window.controller.app.setPref("archiveLevels", levels)
        }
      }
      root.window._runArchive(job, args)
    }
    // Closing the card hands the keyboard back to the listing. The picker
    // and other shell surfaces own it while they are up, so the toplevel
    // is reactivated explicitly instead of trusting the compositor's
    // last-window restore.
    onClosed: {
      root.window._endDialog("archive")
      root.window._focusView()
      root.window.controller.app.controller?.focusWindow()
    }
    onActivationRequested: root.window.controller.app.controller?.focusWindow()
    onCapsToggleRequested: root.window.capsToggleRequested()
  }

  FileManagerShredDialog {
    id: shredDialogItem
    anchors.fill: parent
    z: 92
    onOpenedChanged: if (opened) root.window._beginDialog("shred")
    onSubmitted: (targets, options) => {
      root.window.controller.app.setPref("shredOptions", options)
      root.window._shredSelection(targets, options)
    }
    onClosed: {
      root.window._endDialog("shred")
      root.window._focusView()
      root.window.controller.app.controller?.focusWindow()
    }
    onActivationRequested: root.window.controller.app.controller?.focusWindow()
  }

  FileManagerMountPointDialog {
    id: mountPointDialogItem
    anchors.fill: parent
    z: 92
    onOpenedChanged: if (opened) root.window._beginDialog("mountPoint")
    onSubmitted: request => root.window._runMountPoint(request, true)
    onCancelRequested: root.window._cancelMountPoint()
    onClosed: {
      root.window._endDialog("mountPoint")
      if (root.window._activeDialog === "") root.window._focusView()
    }
  }

  FileManagerOpenWithPicker {
    id: openWithPickerItem
    anchors.fill: parent
    z: 93
    onOpenedChanged: if (opened) root.window._beginDialog("openWith")
    onInventoryRequested: (generation) => root.window._request("applications", {},
      result => openWithPickerItem.setApps(generation, result.apps),
      error => openWithPickerItem.setError(generation,
        String(error.message ?? "Could not list applications")))
    onLaunchRequested: (paths, appId, appName) =>
      root.window._launchOpenWith(paths, appId, appName)
    onClosed: {
      root.window._endDialog("openWith")
      root.window._focusView()
      root.window.controller.app.controller?.focusWindow()
    }
  }

  // Bulk Rename is compiled on its first use. Its preview work belongs to
  // the Files lane and starts only when the popup opens.
  Loader {
    id: bulkRenameLoaderItem

    anchors.fill: parent
    z: 95
    active: false
    source: "FileManagerBulkRename.qml"

    onLoaded: {
      item.width = Qt.binding(function() { return bulkRenameLoaderItem.width })
      item.height = Qt.binding(function() { return bulkRenameLoaderItem.height })
    }
  }

  Connections {
    target: bulkRenameLoaderItem.item

    function onCompleted(renamed, token, rootPath) {
      root.window._bulkRenameCompleted(renamed, token)
    }

    function onClosed() {
      root.window._endDialog("bulkRename")
      root.window._focusView()
      root.window.controller.app.controller?.focusWindow()
    }

    function onActivationRequested() {
      root.window.controller.app.controller?.focusWindow()
    }
  }

  // Print as... is not part of the window's startup tree. The loader
  // compiles the print surface the first time the action is chosen, so
  // neither its QML nor its CUPS reads cost anything before they are
  // needed.
  Loader {
    id: printDialogLoaderItem

    anchors.fill: parent
    z: 94
    active: false
    source: "FileManagerPrintDialog.qml"

    onLoaded: {
      item.width = Qt.binding(function() { return printDialogLoaderItem.width })
      item.height = Qt.binding(function() { return printDialogLoaderItem.height })
    }
  }

  Connections {
    target: printDialogLoaderItem.item

    function onPrintersRequested(requestId, paths) {
      root.window._request("printStatus", { paths: paths }, result => {
        root.window.printDialog?.setPrinters(requestId, result)
        // The dialog read is newer than the menu cache and covers the
        // same facts, so it becomes the cache too.
        FileManagerBackend.printStatus = result
        FileManagerBackend.printStatusAt = Date.now()
      }, error => root.window.printDialog?.setPrintersError(requestId,
        String(error.message ?? "Could not read the printers")))
    }

    function onCapabilitiesRequested(requestId, printer) {
      const stored = root.window.controller.app.prefs.printOptions?.[printer] ?? ({})
      const paths = root.window.printDialog?.targetPaths ?? []
      root.window._request("printCapabilities", {
        printer: printer, paths: paths, stored: stored
      }, result => root.window.printDialog?.setCapabilities(requestId, result),
      error => root.window.printDialog?.setCapabilitiesError(requestId,
        String(error.message ?? "Could not read this printer's capabilities")))
    }

    function onJobsRequested(requestId, printer) {
      root.window._request("printJobs", { printer: printer },
        result => root.window.printDialog?.setJobs(requestId, result),
        error => root.window.printDialog?.setJobsError(requestId,
          String(error.message ?? "Could not read the print queue")))
    }

    function onSubmitRequested(requestId, printer, options) {
      root.window._request("printSubmit", {
        printer: printer, paths: root.window.printDialog?.targetPaths ?? [],
        options: options
      }, result => root.window.printDialog?.setSubmitted(requestId, result),
      error => root.window.printDialog?.setSubmitError(requestId,
        String(error.message ?? "Could not send the print job")))
    }

    function onCancelJobRequested(requestId, printer, jobId) {
      root.window._request("printCancel", { printer: printer, job: jobId },
        result => root.window.printDialog?.setCancelled(requestId, printer, jobId, ""),
        error => root.window.printDialog?.setCancelled(requestId, printer, jobId,
          String(error.message ?? "Could not cancel the print job")))
    }

    function onPreferenceChanged(printer, values) {
      root.window._rememberPrintOptions(printer, values)
    }

    function onSubmitted(printer, documents) {
      root.window._showNotice("Sent " + documents
        + (documents === 1 ? " document to " : " documents to ") + printer)
      root.window._refreshPrintStatus()
    }

    function onClosed() {
      root.window._endDialog("print")
      root.window._focusView()
      root.window.controller.app.controller?.focusWindow()
    }
  }
}
