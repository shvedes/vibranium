// Probe: the File Manager settings overlay, the panel toggles it owns, the
// three startup-folder modes and the Home fallback when a predefined folder is
// unusable. The shell suite creates VB_FM_SETTINGS_DIR with valid/ and last/.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.features.pickers.filePicker
import qs.common

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_FM_SETTINGS_DIR") ?? "")
  property var fm: null
  property int phase: 0
  property int ticks: 0
  property int diagRevision: 0
  property var toggle: null
  property var previewToggle: null
  property var pathField: null

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findNamed(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findNamed(kids[i], name)
      if (hit) return hit
    }
    return null
  }

  function hasIconNamed(node, name) {
    if (!node) return false
    if (node.name === name) return true
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++)
      if (probe.hasIconNamed(kids[i], name)) return true
    return false
  }

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++)
      probe.findAllNamed(kids[i], name, found)
    return found
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.visible = true
      probe.fm._navigate(probe.fixture + "/valid", false)
      probe.kv("constructed", probe.fm !== null)
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      console.log("##DONE##")
      return
    }
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 120
    repeat: true
    running: false

    onTriggered: {
      const fm = probe.fm
      try {
        if (!fm) return
        if (++probe.ticks > 140) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          console.log("##DONE##")
          stateTimer.stop()
          return
        }
        const content = fm.window.contentItem
        if (probe.phase === 0) {
          if (fm.loading || fm.dir !== probe.fixture + "/valid") return
          fm._openSettings()
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          if (!fm.settingsOpen || fm.thumbnailCacheBytes < 0) return
          const card = probe.findNamed(content, "fileManagerSettings")
          const settingsButton = probe.findNamed(content, "fileManagerSettingsButton")
          probe.kv("absolutePathQuoted",
            fm._absolutePathForClipboard("/tmp/My Folder") === "'/tmp/My Folder'"
            && fm._absolutePathForClipboard("/tmp/it's") === "'/tmp/it'\\''s'")
          probe.toggle = probe.findNamed(content, "fileManagerSettingsSidebarToggle")
          probe.previewToggle = probe.findNamed(content,
            "fileManagerSettingsPreviewToggle")
          probe.pathField = probe.findNamed(content, "fileManagerStartupPath")
          const pickButton = probe.findNamed(content, "fileManagerStartupPathPick")
          const startupDescription = probe.findNamed(content,
            "fileManagerStartupDescription")
          probe.kv("startupDescription", startupDescription !== null
            && startupDescription.text === "Choose where the app starts")
          const pathChoice = probe.findNamed(content,
            "fileManagerStartupChoice_path")
          const homeChoice = probe.findNamed(content,
            "fileManagerStartupChoice_home")
          const fieldTop = probe.pathField && pathChoice
            ? probe.pathField.mapToItem(card, 0, 0).y : -1
          const choiceBottom = pathChoice
            ? pathChoice.mapToItem(card, 0, pathChoice.height).y : -1
          const fieldX = probe.pathField
            ? probe.pathField.mapToItem(card, 0, 0).x : -1
          const choiceX = pathChoice
            ? pathChoice.mapToItem(card, 0, 0).x : -1
          probe.kv("startupPathTucked", probe.pathField !== null
            && pathChoice !== null
            && Math.abs(fieldTop - choiceBottom) < 0.5)
          probe.kv("startupPathIndented", probe.pathField !== null
            && pathChoice !== null
            && fieldX - choiceX >= 20
            && fieldX - choiceX <= 40)
          const homeBottom = homeChoice
            ? homeChoice.mapToItem(card, 0, homeChoice.height).y : -1
          const pathTop = pathChoice
            ? pathChoice.mapToItem(card, 0, 0).y : -1
          probe.kv("startupChoicesCompact", pathChoice !== null && homeChoice !== null
            && pathChoice.height <= 38 && homeChoice.height <= 38
            && Math.abs(pathTop - homeBottom) < 0.5)
          probe.kv("startupPathPadded", probe.pathField !== null
            && probe.pathField.parent !== null
            && probe.pathField.parent.height >= 34)
          probe.kv("settingsCard", card !== null && card.visible)
          probe.kv("settingsButton", settingsButton !== null && settingsButton.visible)
          // The pane's query action is the path strip's trailing slot: it sits
          // inside the field's right edge, so the breadcrumbs, the field and
          // the action share one row and no control moves when the mode swaps.
          const pathBar = probe.findNamed(content, "fileManagerPathBar")
          const searchButton = probe.findNamed(content, "fileManagerPathSearchButton")
          const pathLeft = pathBar ? pathBar.mapToItem(content, 0, 0).x : -999
          const pathRight = pathBar
            ? pathBar.mapToItem(content, pathBar.width, 0).x : -999
          const searchLeft = searchButton
            ? searchButton.mapToItem(content, 0, searchButton.height / 2).x : -999
          const searchRight = searchButton
            ? searchButton.mapToItem(content, searchButton.width, searchButton.height / 2).x : -999
          probe.kv("searchBesidePath", pathBar !== null && searchButton !== null
            && searchLeft >= pathLeft - 0.5 && searchRight <= pathRight + 0.5
            && pathRight - searchRight < 12)
          const bulkButton = probe.findNamed(content, "fileManagerBulkRenameButton")
          const splitToggle = probe.findNamed(content, "fileManagerSplitToggle")
          probe.kv("toolbarBulkBeforeSplit", bulkButton !== null && splitToggle !== null
            && bulkButton.mapToItem(content, 0, 0).x
              < splitToggle.mapToItem(content, 0, 0).x)
          probe.kv("pathBarNoPencil", pathBar !== null
            && !probe.hasIconNamed(pathBar, "pencil"))
          probe.kv("sidebarToggle", probe.toggle !== null)
          probe.kv("previewToggle", probe.previewToggle !== null)
          probe.kv("settingsNoClose", card !== null
            && probe.findNamed(card, "fileManagerSettingsClose") === null)
          const sectionTitles = probe.findAllNamed(card, "fileManagerSettingsSectionTitle")
          probe.kv("settingsSectionTitles", sectionTitles.length === 7)
          probe.kv("settingsGeneralFirst", sectionTitles.length === 7
            && sectionTitles[0].text === "GENERAL"
            && sectionTitles[1].text === "VIEW"
            && sectionTitles[2].text === "THUMBNAILS"
            && sectionTitles[3].text === "PANELS"
            && sectionTitles[4].text === "SIDEBAR"
            && sectionTitles[5].text === "WINDOWS"
            && sectionTitles[6].text === "STARTUP FOLDER")
          probe.kv("settingsViewSecond", sectionTitles.length === 7
            && sectionTitles[1].text === "VIEW")
          const tabsInsteadToggle = probe.findNamed(card,
            "fileManagerSettingsTabsInsteadToggle")
          const tabsInsteadBefore = fm.prefs.openNewTabInstead === true
          if (tabsInsteadToggle !== null) tabsInsteadToggle.toggle()
          const tabsInsteadWritten = fm.prefs.openNewTabInstead === !tabsInsteadBefore
          if (tabsInsteadToggle !== null) tabsInsteadToggle.toggle()
          probe.kv("settingsTabsInstead", tabsInsteadToggle !== null && tabsInsteadWritten
            && fm.prefs.openNewTabInstead === tabsInsteadBefore)
          const subtitle = probe.findNamed(card, "fileManagerSettingsSubtitle")
          const subtitleRule = probe.findNamed(card, "fileManagerSettingsSubtitleRule")
          probe.kv("settingsSubtitle", subtitle !== null && subtitle.text === "BY VIEW"
            && sectionTitles.length > 0 && subtitleRule === null
            && subtitle.font.pixelSize < sectionTitles[0].font.pixelSize)
          probe.kv("settingsSectionStyle", sectionTitles.length === 7
            && Math.abs(sectionTitles[0].font.letterSpacing - 1.2) < 0.05
            && sectionTitles[0].font.bold === true
            && Math.abs(sectionTitles[0].opacity - 0.6) < 0.01)
          const hiddenRow = probe.findNamed(card, "fileManagerSettingsHiddenFilesRow")
          const hiddenToggle = probe.findNamed(card,
            "fileManagerSettingsHiddenFilesToggle")
          const hiddenBefore = fm.prefs.showHidden === true
          if (hiddenToggle !== null) hiddenToggle.toggle()
          const hiddenWritten = fm.prefs.showHidden === !hiddenBefore
          if (hiddenToggle !== null) hiddenToggle.toggle()
          probe.kv("settingsHiddenFiles", hiddenRow !== null && hiddenToggle !== null
            && hiddenWritten && fm.prefs.showHidden === hiddenBefore)
          const diagnosticsRow = probe.findNamed(card,
            "fileManagerSettingsDiagnosticsRow")
          probe.kv("diagnosticsRow", diagnosticsRow !== null && diagnosticsRow.visible)
          const clearRow = probe.findNamed(card, "fileManagerSettingsClearThumbnailCache")
          const clearButton = probe.findNamed(clearRow, "fileManagerClearThumbnailCacheButton")
          const sizeLabel = probe.findNamed(clearRow, "fileManagerThumbnailCacheSize")
          probe.kv("thumbnailCacheRow", sizeLabel !== null && sizeLabel.text === "(5 B)"
            && sizeLabel.opacity < 1)
          probe.kv("thumbnailCacheButton", clearButton !== null && clearButton.label === "Clear"
            && clearButton.danger && sizeLabel !== null
            && clearButton.x > sizeLabel.mapToItem(clearRow, sizeLabel.width, 0).x)
          if (clearButton !== null) clearButton.clicked()
          let switchesWork = true
          for (const preference of ["thumbnailImages", "thumbnailVideos", "thumbnailAudio"]) {
            const toggle = probe.findNamed(card, "fileManagerSettingsToggle_" + preference)
            switchesWork = switchesWork && toggle !== null && toggle.checked
            if (toggle !== null) {
              toggle.toggle()
              switchesWork = switchesWork && fm.prefs[preference] === false
              toggle.toggle()
              switchesWork = switchesWork && fm.prefs[preference] === true
            }
          }
          probe.kv("thumbnailToggles", switchesWork)
          const viewLabel = probe.findNamed(content,
            "fileManagerSettingsThumbnailLabel_thumbnailIcons")
          const viewLead = probe.findNamed(viewLabel, "fileManagerSettingsThumbnailPrefix")
          const viewType = probe.findNamed(viewLabel, "fileManagerSettingsThumbnailType")
          const viewTail = probe.findNamed(viewLabel, "fileManagerSettingsThumbnailTail")
          probe.kv("thumbnailViewLabels", viewLabel !== null && viewLead !== null
            && viewLead.text === "Show thumbnails in"
            && viewType !== null && viewType.text === "View"
            && viewTail !== null && viewTail.text === "view"
            && String(viewType.color).toLowerCase()
              === String(Ui.solid("accent")).toLowerCase())
          const subtextNames = [
            "fileManagerSettingsThumbnailSubtext_thumbnailImages",
            "fileManagerSettingsThumbnailSubtext_thumbnailVideos",
            "fileManagerSettingsThumbnailSubtext_thumbnailAudio",
            "fileManagerSettingsThumbnailSubtext_thumbnailIcons",
            "fileManagerSettingsThumbnailSubtext_thumbnailList",
            "fileManagerSettingsThumbnailSubtext_thumbnailDetails",
            "fileManagerSettingsSidebarSubtext",
            "fileManagerSettingsPreviewSubtext"
          ]
          probe.kv("thumbnailSubtexts", subtextNames.every(name => {
            const sub = probe.findNamed(content, name)
            return sub !== null && String(sub.text).length > 0
          }))
          const viewToggle = probe.findNamed(content,
            "fileManagerSettingsToggle_thumbnailIcons")
          const startedIcons = fm.prefs.thumbnailIcons === true
          if (viewToggle !== null) viewToggle.toggle()
          probe.kv("thumbnailViewGate", viewToggle !== null
            && fm.prefs.thumbnailIcons === !startedIcons
            && FileManagerApp.thumbnailsEnabled("image", "icons") === !startedIcons
            && FileManagerApp.thumbnailsEnabled("image", "list") === true
            && FileManagerApp.thumbnailsEnabled("image", "details") === true
            && FileManagerApp.thumbnailsEnabled("image") === true)
          if (viewToggle !== null) viewToggle.toggle()
          const sidebarSections = [
            ["sidebarPlaces", "fileManagerPlaces"],
            ["sidebarBookmarks", "fileManagerBookmarks"],
            ["sidebarNetworks", "fileManagerNetworks"],
            ["sidebarDisks", "fileManagerDisks"]
          ]
          let sidebarSwitches = true
          for (const [preference, sectionName] of sidebarSections) {
            const section = probe.findNamed(content, sectionName)
            const sidebarToggle = probe.findNamed(content,
              "fileManagerSettingsToggle_" + preference)
            sidebarSwitches = sidebarSwitches && section !== null && section.shown === true
              && sidebarToggle !== null
            if (sidebarToggle !== null) {
              sidebarToggle.toggle()
              sidebarSwitches = sidebarSwitches && fm.prefs[preference] === false
                && section !== null && section.shown === false
              sidebarToggle.toggle()
              sidebarSwitches = sidebarSwitches && fm.prefs[preference] === true
                && section !== null && section.shown === true
            }
          }
          probe.kv("sidebarSectionToggles", sidebarSwitches)
          const imageLabel = probe.findNamed(content,
            "fileManagerSettingsThumbnailLabel_thumbnailImages")
          const imagePrefix = probe.findNamed(imageLabel,
            "fileManagerSettingsThumbnailPrefix")
          const imageType = probe.findNamed(imageLabel,
            "fileManagerSettingsThumbnailType")
          probe.kv("thumbnailLabels", imageLabel !== null && imagePrefix !== null
            && imagePrefix.text === "Show thumbnails for"
            && imageType !== null && imageType.text === "Images"
            && String(imageType.color).toLowerCase()
              === String(Ui.solid("accent")).toLowerCase())
          const sectionRules = probe.findAllNamed(card, "fileManagerSettingsSectionRule")
          const ruleLeft = sectionRules.length > 0 && sectionTitles.length > 0
            ? sectionRules[0].mapToItem(card, 0, 0).x : -1
          const ruleRight = sectionRules.length > 0
            ? sectionRules[0].mapToItem(card, sectionRules[0].width, 0).x : -1
          const titleRight = sectionTitles.length > 0
            ? sectionTitles[0].mapToItem(card, sectionTitles[0].width, 0).x : -1
          probe.kv("settingsSectionRules", sectionRules.length === 6
            && ruleLeft > titleRight
            && ruleRight > ruleLeft
            && card !== null && ruleRight <= card.width + 0.5
            && card.width - ruleRight < 40)
          const startedOpen = fm.prefs.sidebarOpen === true
          if (probe.toggle !== null) probe.toggle.toggle()
          probe.kv("sidebarToggleWrites", fm.prefs.sidebarOpen === !startedOpen)
          if (probe.toggle !== null) probe.toggle.toggle()
          probe.kv("sidebarToggleRestores", fm.prefs.sidebarOpen === startedOpen)
          const startedPreview = fm.prefs.preview === true
          if (probe.previewToggle !== null) probe.previewToggle.toggle()
          probe.kv("previewToggleWrites", fm.prefs.preview === !startedPreview)
          if (probe.previewToggle !== null) probe.previewToggle.toggle()
          probe.kv("previewToggleRestores", fm.prefs.preview === startedPreview)

          fm._setStartupMode("home")
          probe.kv("pathDisabledForHome", probe.pathField !== null
            && probe.pathField.enabled === false && probe.pathField.opacity < 0.6)
          probe.kv("pickDisabledForHome", pickButton !== null && !pickButton.enabled)
          fm._setStartupMode("last")
          probe.kv("pathDisabledForLast", probe.pathField !== null
            && probe.pathField.enabled === false && probe.pathField.opacity < 0.6)
          probe.kv("pickDisabledForLast", pickButton !== null && !pickButton.enabled)
          fm._setStartupMode("path")
          probe.kv("pathEnabledForPath", probe.pathField !== null
            && probe.pathField.enabled === true && probe.pathField.opacity > 0.99)
          probe.kv("pickEnabledForPath", pickButton !== null && pickButton.enabled)
          const ring = probe.findNamed(card, "fileManagerStartupChoiceRing_path")
          const dot = probe.findNamed(card, "fileManagerStartupChoiceDot_path")
          const ringCenter = ring
            ? ring.mapToItem(card, ring.width / 2, ring.height / 2) : null
          const dotCenter = dot
            ? dot.mapToItem(card, dot.width / 2, dot.height / 2) : null
          probe.kv("radioDotCentered", ringCenter !== null && dotCenter !== null
            && dot.visible === true
            && Math.abs(ringCenter.x - dotCenter.x) < 0.01
            && Math.abs(ringCenter.y - dotCenter.y) < 0.01)
          const fieldRight = probe.pathField
            ? probe.pathField.mapToItem(card, probe.pathField.width, 0).x : -1
          const pickLeft = pickButton ? pickButton.mapToItem(card, 0, 0).x : -1
          probe.kv("startupPathPick", pickButton !== null && probe.pathField !== null
            && pickLeft >= fieldRight - 0.5 && pickLeft - fieldRight <= 12)
          probe.kv("startupPathPickSquare", pickButton !== null && probe.pathField !== null
            && Math.abs(pickButton.width - pickButton.height) < 0.01
            && Math.abs(pickButton.height - probe.pathField.height) < 0.5)
          pickButton.clicked()
          probe.kv("startupPickMode", FilePicker.current !== null
            && FilePicker.current.mode === "folder")
          const pickedFolder = probe.fixture + "/valid/picked"
          FilePicker.finish([pickedFolder])
          probe.kv("startupPickApplied", String(fm.prefs.startupPath) === pickedFolder
            && String(fm.prefs.startupMode) === "path"
            && String(fm.settingsStartupPath) === pickedFolder)
          const preset = probe.fixture + "/last"
          probe.pathField.type(preset)
          probe.kv("pathLive", String(fm.prefs.startupPath) === preset)
          probe.pathField.accepted(preset)
          probe.kv("settingsClosed", !fm.settingsOpen)
          probe.kv("pathCommitted", String(fm.prefs.startupPath) === preset)

          FileManagerApp.setPref("startupMode", "last")
          FileManagerApp.lastDir = probe.fixture + "/last"
          fm._openStartupDir()
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          if (fm.loading || fm.dir !== probe.fixture + "/last") return
          probe.kv("lastStartup", true)
          FileManagerApp.setPref("startupMode", "home")
          fm._openStartupDir()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (fm.loading || fm.dir !== Paths.home) return
          probe.kv("homeStartup", true)
          FileManagerApp.setPref("startupMode", "path")
          FileManagerApp.setPref("startupPath", probe.fixture + "/valid")
          fm._openStartupDir()
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          if (fm.loading || fm.dir !== probe.fixture + "/valid") return
          probe.kv("pathStartup", true)
          FileManagerApp.setPref("startupPath", probe.fixture + "/missing")
          fm._openStartupDir()
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          if (fm.loading || fm.dir !== Paths.home) return
          probe.kv("fallbackHome", true)
          probe.kv("fallbackNotice", fm.noticeError === true
            && String(fm.notice) === probe.fixture + "/missing not found")
          probe.kv("fallbackExplains", String(fm.notice) === probe.fixture + "/missing not found")
          fm._openSettings()
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          if (!fm.settingsOpen || fm.thumbnailCacheBusy) return
          probe.kv("thumbnailCacheCleared", fm.thumbnailCacheBytes === 0)
          // Local and remote limits are independent numeric MiB fields with
          // the same typing, wheel, ceiling and zero-means-unlimited rules.
          const localField = probe.findNamed(content, "fileManagerLocalThumbnailMax")
          const localSubtext = probe.findNamed(content,
            "fileManagerLocalThumbnailSizeSubtext")
          const localNotice = probe.findNamed(content,
            "fileManagerLocalThumbnailNotice")
          const viewSubtitle = probe.findAllNamed(content, "fileManagerSettingsSubtitle")
            .find(item => String(item.text) === "BY VIEW")
          const localBeforeView = localField !== null && viewSubtitle !== null
            && localField.mapToItem(content, 0, 0).y
              < viewSubtitle.mapToItem(content, 0, 0).y
          localField.input.text = "12"
          localField.edited("12")
          fm._commitLocalMaxMiB()
          const typedLocal = fm.prefs.thumbnailLocalMaxBytes === 12 * 1024 * 1024
            && localField.input.text === "12"
          fm._stepLocalMaxMiB(-1)
          const wheelLocal = fm.prefs.thumbnailLocalMaxBytes === 11 * 1024 * 1024
          localField.input.text = "251"
          localField.edited("251")
          fm._commitLocalMaxMiB()
          // The exact 250 MiB ceiling stays a finite budget; only a value
          // above it takes the shared unlimited path.
          localField.input.text = "250"
          localField.edited("250")
          fm._commitLocalMaxMiB()
          const atCeiling = fm.prefs.thumbnailLocalMaxBytes === 250 * 1024 * 1024
            && FileManagerApp.localThumbnailBudget() === 250 * 1024 * 1024
          localField.input.text = "0"
          localField.edited("0")
          fm._commitLocalMaxMiB()
          probe.kv("localMaxCeilingBoundary", atCeiling)
          // The unset/invalid fallback is the section's own default, not the
          // remote section's: 25 MiB local, 8 MiB remote, zero unchanged.
          probe.kv("localMaxDefault",
            FileManagerApp._normalizedLocalMaxBytes(NaN) === 25 * 1024 * 1024
            && FileManagerApp._normalizedLocalMaxBytes(-1) === 25 * 1024 * 1024
            && FileManagerApp._normalizedRemoteMaxBytes(NaN) === 8 * 1024 * 1024)
          // Both numeric fields own the shared wheel gesture; neither asks the
          // field to hold focus first.
          probe.kv("localMaxWheelShared", localField.wheelAdjustable === true)
          probe.kv("localMaxNumericInput", typedLocal && wheelLocal
            && fm.prefs.thumbnailLocalMaxBytes === 0
            && localField.input.text === "0"
            && localField.input.validator !== null
            && localField.input.validator.top === 999
            && localBeforeView)
          probe.kv("localMaxZeroIsUnlimited",
            fm.prefs.thumbnailLocalMaxBytes === 0
            && FileManagerApp.localThumbnailBudget() === -1
            && String(localSubtext?.text ?? "").includes("0 means unlimited"))
          probe.kv("localThumbnailNotice", localNotice !== null
            && localNotice.height > 24 && localNotice.children.length > 0)
          probe.kv("localMaxIndependent",
            fm.prefs.thumbnailRemoteMaxBytes === 8 * 1024 * 1024)
          // One numeric MiB field: typing, the wheel and the ceiling all use
          // the same commit path and the same authoritative preference.
          const maxField = probe.findNamed(content,
            "fileManagerRemoteThumbnailMax")
          FileManagerApp.setPref("thumbnailRemote", true)
          maxField.input.text = "8"
          maxField.edited("8")
          fm._commitRemoteMaxMiB()
          const typed = fm.prefs.thumbnailRemoteMaxBytes === 8 * 1024 * 1024
            && maxField.input.text === "8"
          fm._stepRemoteMaxMiB(1)
          const wheel = fm.prefs.thumbnailRemoteMaxBytes === 9 * 1024 * 1024
          maxField.input.text = "150"
          maxField.edited("150")
          fm._commitRemoteMaxMiB()
          probe.kv("remoteMaxNumericInput", typed && wheel
            && fm.prefs.thumbnailRemoteMaxBytes === 0
            && maxField.input.text === "0"
            && maxField.input.validator !== null
            && maxField.input.validator.bottom === 0)
          probe.kv("remoteMaxZeroIsUnlimited",
            fm.prefs.thumbnailRemoteMaxBytes === 0
            && String(probe.findNamed(content,
              "fileManagerRemoteThumbnailSizeSubtext")?.text ?? "").includes(
                "0 means unlimited"))
          fm._openDiagnostics()
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          // The card fades in with the shared reveal, so its first visible
          // frame follows the open flag by one animation step.
          if (!fm.diagnosticsOpen || fm.diagnosticsLoading
              || fm.diagnosticsReveal <= 0.001) return
          const card = probe.findNamed(content, "fileManagerDiagnostics")
          const names = fm.diagnosticsDaemons.map(row => String(row.name)).join(",")
          probe.kv("diagnosticsCard", card !== null && card.visible)
          const sectionHeaders = probe.findAllNamed(card,
            "fileManagerSettingsSectionHeader")
          probe.kv("diagnosticsSections",
            probe.findAllNamed(card, "fileManagerSettingsSectionTitle").map(item => item.text).join(","))
          probe.kv("diagnosticsSectionAir", sectionHeaders.length === 4
            && sectionHeaders.every(header => {
              const label = probe.findNamed(header, "fileManagerSettingsSectionTitle")
              return label !== null && header.height - label.height === Ui.l
            }))
          probe.kv("diagnosticsRows",
            names === "gvfs,gvfs-mtp,glib,mediainfo,libvips,libffmpegthumbnailer,libarchive,liblzma,libzip,cups,cupsd,cups-default")
          probe.kv("diagnosticsHealthyGreen", fm.diagnosticsDaemons.length === 12
            && fm.diagnosticsDaemons.every(row =>
              ["healthy", "degraded", "missing", "blocked"].includes(String(row.state)))
            && fm._diagnosticColor("healthy") === Ui.solid("green"))
          probe.kv("diagnosticsStates", fm._diagnosticColor("missing")
            === Ui.solid("red")
            && fm._diagnosticColor("degraded") === Ui.solid("yellow")
            && fm._diagnosticColor("blocked") === Ui.solid("red"))
          const summaryState = probe.findNamed(card, "fileManagerDiagnosticsSummaryState")
          const count = probe.findNamed(card, "fileManagerDiagnosticsCheckCount")
          probe.kv("diagnosticsSummary",
            summaryState !== null && count !== null
            && ["Operational", "Partially operational", "Degraded", "Unknown"].includes(
              String(summaryState.text))
            && String(count.text) === "12 checks")
          const healthBar = probe.findNamed(card, "fileManagerDiagnosticsHealthBar")
          const healthSegments = probe.findAllNamed(card,
            "fileManagerDiagnosticsHealthSegment")
          const healthCorner = healthBar
            ? Math.min(healthBar.height / 2, RoundingPolicy.radius) : -1
          const segmentStates = ["healthy", "degraded", "missing", "blocked"]
          const expectedSegments = segmentStates.filter(state =>
            Number(fm.diagnosticsSummary.counts?.[state] ?? 0) > 0).length
          probe.kv("diagnosticsHealthBar", healthBar !== null
            && healthBar.radius === healthCorner
            && healthSegments.length === expectedSegments
            && (healthSegments.length === 0
              || (healthSegments[0].topLeftRadius === healthCorner
                && healthSegments[0].bottomLeftRadius === healthCorner
                && healthSegments[0].topRightRadius
                  === (healthSegments.length === 1 ? healthCorner : 0)
                && healthSegments[healthSegments.length - 1].topRightRadius
                  === healthCorner)))
          const summaryDot = probe.findNamed(card, "fileManagerDiagnosticsSummaryDot")
          probe.kv("diagnosticsSummaryDot", summaryDot !== null
            && summaryDot.radius === Math.min(summaryDot.width / 2, RoundingPolicy.radius))
          const scroll = probe.findNamed(card, "fileManagerDiagnosticsScroll")
          const scrollBar = probe.findNamed(card, "fileManagerDiagnosticsScrollBar")
          probe.kv("diagnosticsScrollGutter", scroll !== null && scrollBar !== null
            && scroll.parent.width - scroll.width >= 12
            && scrollBar.x >= scroll.x + scroll.width)
          const messages = probe.findAllNamed(card, "fileManagerDiagnosticsMessage")
          const accents = probe.findAllNamed(card, "fileManagerDiagnosticsAccent")
          probe.kv("diagnosticsMessageBlocks",
            messages.length === 12 && accents.length === 12
            && messages.every(item => item.height > 0 && item.width > 0))
          const statuses = probe.findAllNamed(card, "fileManagerDiagnosticsStatus")
          probe.kv("diagnosticsStatusLabels", statuses.length === 12
            && statuses.every(item => item.x + item.width <= item.parent.width + 0.5
              && String(item.color) === String(fm._diagnosticColor(String(item.text)))))
          probe.kv("diagnosticsCopyReport",
            probe.findNamed(card, "fileManagerDiagnosticsCopyReport") !== null
            && probe.findNamed(card, "fileManagerDiagnosticsRecheck") !== null)
          const report = fm._diagnosticsReport()
          probe.kv("diagnosticsReport",
            report.startsWith("Diagnostics\n\n")
            && report.includes("12 checks")
            && report.includes("FILESYSTEM & DEVICES")
            && report.includes("CUPS library loaded successfully.")
            && report.includes("— "))
          probe.kv("settingsBehindDiagnostics", fm.settingsOpen === true)
          probe.diagRevision = fm.diagnosticsRevision
          fm._recheckDiagnostics()
          probe.kv("diagnosticsRecheckStarted", fm.diagnosticsLoading === true)
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          if (fm.diagnosticsLoading || fm.diagnosticsRevision <= probe.diagRevision) return
          probe.kv("diagnosticsRecheck",
            fm.diagnosticsRevision === probe.diagRevision + 1
            && fm.diagnosticsGroups.length === 4
            && String(probe.findNamed(content,
              "fileManagerDiagnosticsSummaryState")?.text ?? "") !== "")
          const firstEscape = { key: Qt.Key_Escape, modifiers: 0, accepted: false }
          fm._keyPressed(firstEscape)
          probe.kv("escapeClosesDiagnostics", firstEscape.accepted
            && !fm.diagnosticsOpen && fm.settingsOpen)
          const escape = { key: Qt.Key_Escape, modifiers: 0, accepted: false }
          fm._keyPressed(escape)
          probe.kv("escapeClosesSettings", escape.accepted && !fm.settingsOpen)
          const openComma = { key: Qt.Key_Comma, modifiers: Qt.ControlModifier, accepted: false }
          fm._keyPressed(openComma)
          probe.kv("ctrlCommaOpensSettings", openComma.accepted && fm.settingsOpen)
          const closeComma = { key: Qt.Key_Comma, modifiers: Qt.ControlModifier, accepted: false }
          fm._keyPressed(closeComma)
          probe.kv("ctrlCommaClosesSettings", closeComma.accepted && !fm.settingsOpen)
          probe.kv("probe.error", "")
          console.log("##DONE##")
          stateTimer.stop()
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": "
          + (e && e.message ? e.message : e))
        console.log("##DONE##")
        stateTimer.stop()
      }
    }
  }
}
