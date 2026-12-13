// Probe: print menu gating and the Print as... preference store.
//
// The dialog itself is exercised by the static contract checks and by the
// backend's IPP replies; this probe covers the window-side decision that must
// stay synchronous: which rows get Print / Print as..., and what survives a
// preference write. No printer is contacted.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1200
  height: 800
  property var fm: null
  property int ticks: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function row(name, mime, extra) {
    return Object.assign({ name: name, path: "/tmp/" + name,
      pathKey: "test-key-" + name,
      mime: mime, isDir: false, broken: false }, extra ?? {})
  }

  function labels(rows, pane) {
    const entries = probe.fm._printMenuEntries(rows, pane)
    return entries === null ? "null" : entries.map(entry => entry.label).join("|")
  }

  function findNamed(node, name) {
    if (node === null || node === undefined) return null
    if (node.objectName === name) return node
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function allNamed(node, name, out) {
    if (node === null || node === undefined) return out
    if (node.objectName === name) out.push(node)
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i)
      probe.allNamed(children[i], name, out)
    return out
  }

  function shown(node) {
    for (let item = node; item !== null && item !== undefined; item = item.parent) {
      if (item.visible === false) return false
    }
    return true
  }

  Component {
    id: fmComp

    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("error", "")
    // The probe asserts destinations, not frames: the shared motion override
    // lands every reveal in the tick it starts, so a synchronous sample reads
    // the value the transition was heading for.
    MotionPolicy.debugDisabled = true
    // Invalid stored values must not reach the dialog.
    FileManagerApp.setPref("printPrinter", "  P2  ")
    FileManagerApp.setPref("printOptions", {
      "P1": { copies: 3, collate: true, media: "a4",
        pageRanges: "1-2", bogus: true },
      "  ": { copies: 2 },
      "P2": { copies: 0, collate: "yes", media: 42 },
      "P3": { copies: 12000, media: "x".repeat(300) }
    })
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.width = 1200
      probe.fm.window.height = 800
      probe.fm.window.visible = true
    } catch (e) {
      probe.kv("error", e)
      console.log("##DONE##")
    }
  }

  Timer {
    interval: 120
    repeat: true
    running: true

    onTriggered: {
      if (probe.fm === null) return
      probe.ticks++
      if (probe.ticks < 8) return
      stop()
      const fm = probe.fm
      try {
        probe.kv("printerPref", FileManagerApp.prefs.printPrinter)
        probe.kv("storedOptions", JSON.stringify(FileManagerApp.prefs.printOptions))
        const storedPrint = JSON.stringify(FileManagerApp.prefs.printOptions)
        probe.kv("storedHasCopies", storedPrint.indexOf("copies") >= 0)
        probe.kv("storedHasPageRanges", storedPrint.indexOf("pageRanges") >= 0)

        const mixed = [probe.row("a.txt", "text/plain"),
          probe.row("b.pdf", "application/pdf")]
        const pdf = [probe.row("b.pdf", "application/pdf")]
        const photo = [probe.row("c.png", "image/png")]
        const wide = [probe.row("d.txt", "text/plain")]

        fm._printStatus = {
          available: true, defaultPrinter: "P1",
          printers: [
            { name: "P1", formats: ["text/plain", "application/pdf"] },
            { name: "P2", formats: ["text/plain"] }
          ]
        }
        const buildStart = Date.now()
        for (let i = 0; i < 1000; ++i) fm._printMenuEntries(mixed, "main")
        probe.kv("menuBuildMicros", (Date.now() - buildStart) * 1000 / 1000)
        probe.kv("both", probe.labels(mixed, "main"))
        probe.kv("pdfDefault", probe.labels(pdf, "main"))
        probe.kv("photoUnsupported", probe.labels(photo, "main"))
        probe.kv("split", probe.labels(mixed, "split"))

        fm._printStatus = {
          available: true, defaultPrinter: "P2",
          printers: [
            { name: "P1", formats: ["text/plain", "application/pdf"] },
            { name: "P2", formats: ["text/plain"] }
          ]
        }
        probe.kv("pdfNoDefault", probe.labels(pdf, "main"))

        fm._printStatus = {
          available: true, defaultPrinter: "P1",
          printers: [{ name: "P1", formats: ["application/vnd.cups-raw"] }]
        }
        probe.kv("rawQueue", probe.labels(pdf, "main"))

        fm._printStatus = {
          available: true, defaultPrinter: "P1",
          printers: [{ name: "P1", formats: ["text/*"] }]
        }
        probe.kv("wildcard", probe.labels(wide, "main"))

        fm._printStatus = {
          available: true, defaultPrinter: "P1",
          printers: [{ name: "P1", formats: ["text/plain", "application/pdf"] }]
        }
        probe.kv("folderRow", probe.labels([
          probe.row("dir", "inode/directory", { isDir: true })], "main"))
        probe.kv("deviceRow", probe.labels([
          probe.row("sda", "block/device", { kind: "device" })], "main"))
        probe.kv("untypedRow", probe.labels([
          probe.row("blob", "")], "main"))
        probe.kv("brokenRow", probe.labels([
          probe.row("gone", "text/plain", { broken: true })], "main"))
        probe.kv("relativeRow", probe.labels([
          probe.row("rel", "text/plain", { path: "rel" })], "main"))
        probe.kv("devRow", probe.labels([
          probe.row("null", "text/plain", { path: "/dev/null" })], "main"))
        probe.kv("emptySelection", probe.labels([], "main"))

        fm._printStatus = {
          available: false, defaultPrinter: "", printers: []
        }
        probe.kv("unavailable", probe.labels(mixed, "main"))

        fm._printStatus = {
          available: true, defaultPrinter: "P1",
          printers: [{ name: "P1", formats: ["text/plain", "application/pdf"] }]
        }
        fm.splitDir = "sftp://example.test/work"
        probe.kv("remoteSplit", probe.labels(mixed, "split"))
        fm.splitDir = ""
        probe.kv("localSplit", probe.labels(mixed, "split"))

        // The window owns the popup. Open it through the same verb the menu
        // uses, then feed the reply the host would have delivered. The three
        // stamps bound the window-side initialization cost: opening resets and
        // requests printers, the printer reply selects a queue and requests
        // capabilities, and the capability reply is the last input the form
        // needs before it can become interactive.
        const tOpen = Date.now()
        fm._openPrintDialog(mixed, "main")
        const tOpened = Date.now()
        const dialog = probe.findNamed(fm.window.contentItem, "fileManagerPrintDialog")
        probe.kv("dialogFound", dialog !== null)
        if (dialog !== null) {
          probe.kv("dialogOpen", dialog.opened)
          probe.kv("dialogLabel", dialog.targetLabel)
          probe.kv("dialogPaths", dialog.targetPaths.length)
          probe.kv("dialogKeyed", dialog.targetPaths.every(target =>
            typeof target === "object" && String(target.pathKey ?? "") !== ""))
          probe.kv("modalWhileOpen", fm.modalActive)
          dialog.setPrinters(dialog._printersRequest, {
            available: true, defaultPrinter: "P1", error: "",
            mimeTypes: ["text/plain", "application/pdf"],
            printers: [{ name: "P1", displayName: "One", state: "idle",
              default: true, reasons: [], accepting: true,
              formats: ["text/plain", "application/pdf"] },
            { name: "P2", displayName: "Two", state: "idle",
              default: false, reasons: [], accepting: true,
              formats: ["text/plain", "application/pdf"] },
            { name: "P3", displayName: "Photo", state: "idle",
              default: false, reasons: [], accepting: true,
              formats: ["image/jpeg"] }]
          })
          dialog.setPrinters(dialog._printersRequest - 1, {
            available: true, defaultPrinter: "P1", error: "",
            mimeTypes: ["text/plain", "application/pdf"],
            printers: [{ name: "P1", displayName: "One", state: "idle",
              default: true, reasons: [], accepting: true,
              formats: ["text/plain", "application/pdf"] }]
          })
          probe.kv("stalePrinter", dialog.printer)
          const tPrinters = Date.now()
          const previewBeforeCaps = probe.findNamed(dialog, "fileManagerPrintPreview")
          probe.kv("previewHiddenBeforeCapabilities", previewBeforeCaps !== null
            && !previewBeforeCaps.visible)
          // While the capability reply is in flight the form shows its
          // skeleton, built from the same heading and control geometry as the
          // rows it stands in for.
          const skeleton = probe.findNamed(dialog, "fileManagerPrintSkeleton")
          const skeletonRows = probe.allNamed(dialog, "fileManagerPrintSkeletonRow", [])
          probe.kv("skeletonShown", skeleton !== null && probe.shown(skeleton)
            && dialog.configLoading)
          probe.kv("skeletonRows", skeletonRows.length)
          probe.kv("skeletonMatchesRows", skeletonRows.length > 0
            && skeletonRows.every(row => row.height === 56))
          dialog.setCapabilities(dialog._capabilityRequest, {
            printer: "P2",
            options: {
              copies: { min: 1, max: 9, default: 1 },
              media: { values: [{ id: "a4", label: "A4" },
                { id: "letter", label: "Letter" }], default: "a4" },
              source: { values: [{ id: "tray-1", label: "Tray 1" },
                { id: "tray-2", label: "Tray 2" }], default: "tray-1" },
              orientation: { values: [{ id: "3", label: "Portrait" },
                { id: "4", label: "Landscape" }], default: "3" },
              color: { values: [{ id: "color", label: "Color" },
                { id: "monochrome", label: "Monochrome" }], default: "monochrome" },
              sides: { values: [{ id: "one-sided", label: "One-sided" },
                { id: "two-sided-long-edge", label: "Two-sided (long edge)" }],
                default: "one-sided" },
              quality: { values: [{ id: "3", label: "Draft" },
                { id: "4", label: "Normal" }], default: "4" },
              pagesPerSheet: { values: [{ id: "1", label: "1 page" },
                { id: "2", label: "2 pages" }], default: "1" },
              printScaling: { values: [{ id: "auto", label: "Automatic" },
                { id: "fit", label: "Fit to page" }], default: "auto" },
              pageRanges: { default: "" }
            },
            values: { copies: 1, media: "a4", source: "tray-1", orientation: "3",
              color: "monochrome", sides: "one-sided", quality: "4",
              pagesPerSheet: "1", printScaling: "auto", pageRanges: "" },
            mediaSizes: { a4: { width: 210, height: 297 },
              letter: { width: 215.9, height: 279.4 } },
            constraints: { sourcesByMedia: { a4: ["tray-1"], letter: ["tray-2"] },
              typesByMedia: {} }
          })
          const tCapabilities = Date.now()
          probe.kv("openResetMs", tOpened - tOpen)
          probe.kv("printersApplyMs", tPrinters - tOpened)
          probe.kv("capabilityApplyMs", tCapabilities - tPrinters)
          probe.kv("configReadyMs", tCapabilities - tOpen)
          probe.kv("dialogPrinter", dialog.printer)
          probe.kv("dialogCanSubmit", dialog.canSubmit)
          const previewAfterCaps = probe.findNamed(dialog, "fileManagerPrintPreview")
          probe.kv("previewShownWithCapabilities", previewAfterCaps !== null
            && previewAfterCaps.visible)
          const controls = probe.findNamed(dialog, "fileManagerPrintConfigControls")
          probe.kv("skeletonHidden", skeleton === null || !probe.shown(skeleton))
          probe.kv("controlsVisible", controls !== null && probe.shown(controls)
            && controls.opacity === 1)
          const helps = probe.allNamed(dialog, "fileManagerPrintFieldHelp", [])
            .filter(icon => icon.visible)
          const helpTips = probe.allNamed(fm.window.contentItem,
            "fileManagerPrintFieldHelpTip", [])
          probe.kv("fieldHelps", helps.length)
          probe.kv("fieldHelpTips", helps.length > 0 && helps.every(icon =>
            helpTips.some(tip => tip.anchorItem === icon
              && String(tip.text).length > 0)))
          dialog.submitting = true
          dialog._selectPrinter("P1")
          probe.kv("printerDuringSubmit", dialog.printer)
          dialog.submitting = false
          probe.kv("rangeValid", dialog._rangeValid("1-3, 5"))
          probe.kv("rangeReversed", dialog._rangeValid("4-2"))
          probe.kv("rangeZero", dialog._rangeValid("0"))
          probe.kv("rangeGarbage", dialog._rangeValid("1,,2"))
          const title = probe.findNamed(dialog, "fileManagerPrintTitle")
          probe.kv("dialogTitle", title === null ? "missing" : title.text)
          const card = probe.findNamed(dialog, "fileManagerPrintCard")
          const preview = probe.findNamed(dialog, "fileManagerPrintPreview")
          const previewPane = probe.findNamed(dialog, "fileManagerPrintPreviewPane")
          const configPane = probe.findNamed(dialog, "fileManagerPrintConfigPane")
          const pagesField = probe.findNamed(dialog, "fileManagerPrintPages")
          const pagesHelp = probe.findNamed(dialog, "fileManagerPrintPagesHelp")
          const pagesTip = probe.findNamed(fm.window.contentItem,
            "fileManagerPrintPagesHelpTip")
          probe.kv("pagesHelp", pagesHelp !== null && pagesTip !== null
            && pagesTip.anchorItem === pagesHelp && String(pagesTip.text).indexOf("1-3") >= 0)
          const sidesRow = probe.findNamed(dialog, "fileManagerPrintSidesRow")
          probe.kv("previewKind", preview?.kind)
          probe.kv("pdfStructure", preview !== null && preview.kind === "pdf"
            && preview.pdfBlocks.some(block => block.kind === "figure")
            && preview.pdfBlocks.filter(block => block.kind === "line").length >= 8)
          probe.kv("previewPortraitPaper", preview !== null
            && Math.abs(preview.paperWidth / preview.paperHeight - 210 / 297) < 0.01)
          probe.kv("splitRatio", previewPane !== null && configPane !== null
            && Math.abs(previewPane.width / (previewPane.width + 16 + configPane.width)
              - 0.45) < 0.01)
          probe.kv("headerClose", probe.findNamed(dialog, "fileManagerPrintClose") !== null)
          const footer = probe.findNamed(dialog, "fileManagerPrintFooter")
          probe.kv("fixedChrome", footer !== null && card !== null
            && footer.y + footer.height === card.height)
          probe.kv("summaryShown",
            (probe.findNamed(dialog, "fileManagerPrintSummary")?.text ?? "").length > 0)
          const printerRow = probe.findNamed(dialog, "fileManagerPrintPrinterRow")
          probe.kv("printerStatusInline", printerRow !== null && printerRow.detail !== ""
            && probe.findNamed(dialog, "fileManagerPrintState") === null)
          const printerValue = probe.findNamed(printerRow, "dropdownFieldValue")
          const printerDetail = probe.findNamed(printerRow, "dropdownFieldDetail")
          probe.kv("printerNameHugsDetail", printerValue !== null && printerDetail !== null
            && Math.abs(printerValue.width
              - Math.min(printerValue.implicitWidth, printerValue._available * 0.5)) < 0.5
            && printerDetail.x > printerValue.x + printerValue.width)
          const queueButton = probe.findNamed(dialog, "fileManagerPrintQueue")
          const submitButton = probe.findNamed(dialog, "fileManagerPrintSubmit")
          probe.kv("footerCompact", footer !== null && footer.height <= 48
            && queueButton !== null && queueButton.height <= 26
            && submitButton !== null && submitButton.height <= 26)
          probe.kv("footerIcons", queueButton !== null && String(queueButton.icon) !== ""
            && submitButton !== null && String(submitButton.icon) !== "")

          const mediaRow = probe.findNamed(dialog, "fileManagerPrintMediaRow")
          dialog._openChooser("media", mediaRow)
          const chooser = probe.findNamed(dialog, "fileManagerPrintChooser")
          probe.kv("chooserAnchored", chooser !== null && mediaRow !== null
            && chooser.anchorItem === mediaRow.controlItem)
          probe.kv("fieldHitArea", mediaRow !== null
            && mediaRow.hitArea.height === mediaRow.controlItem.height
            && mediaRow.hitArea.width === mediaRow.controlItem.width
            && mediaRow.hitArea.y === mediaRow.controlItem.y)
          probe.kv("chooserInSurface", chooser !== null
            && chooser.width === dialog.width && chooser.height === dialog.height)
          probe.kv("chooserBelowAnchor", chooser !== null
            && chooser._place.y >= chooser.anchorRect.y + chooser.anchorRect.height)
          const chooserList = probe.findNamed(dialog, "fileManagerPrintChooserList")
          chooserList?.forceActiveFocus()
          probe.kv("chooserOpen", dialog.chooserOpen)
          probe.kv("chooserTitle", dialog.chooserTitle)
          probe.kv("chooserCount", dialog._chooserEntries().length)
          probe.kv("choicesExclusive", dialog.overlayOpen && card !== null
            && card.enabled === false)
          probe.kv("chooserFocus", chooserList !== null && chooserList.activeFocus)
          dialog._choose("letter")
          probe.kv("chooserClosed", !dialog.chooserOpen)
          probe.kv("overlayRestoresCard", card !== null && card.enabled)
          dialog._openChooser("media", mediaRow)
          probe.findNamed(dialog, "fileManagerPrintChooser")?.close()
          probe.kv("chooserDismissed", !dialog.chooserOpen && card !== null && card.enabled)
          probe.kv("chosenMedia", dialog._choiceLabel("media"))
          probe.kv("constrainedSource", dialog._choiceLabel("source"))
          probe.kv("previewLetterPaper", preview !== null
            && Math.abs(preview.paperWidth / preview.paperHeight - 215.9 / 279.4) < 0.01)

          const orientationRow = probe.findNamed(dialog, "fileManagerPrintOrientationRow")
          dialog._openChooser("orientation", orientationRow)
          dialog._choose("4")
          probe.kv("previewLandscape", preview?.landscape === true)
          probe.kv("previewLandscapePaper", preview !== null
            && Math.abs(preview.paperWidth / preview.paperHeight - 279.4 / 215.9) < 0.01)
          dialog._openChooser("orientation", orientationRow)
          dialog._choose("3")

          dialog._openChooser("printer", printerRow)
          probe.kv("printerChoices", dialog._chooserEntries().length)
          probe.kv("printerEntryStatusInline", dialog._chooserEntries().length > 0
            && dialog._chooserEntries().every(entry => entry.detail !== ""))
          probe.kv("unsupportedPrinterDisabled",
            dialog._chooserEntries().find(entry => entry.id === "P3")?.disabled === true)
          const printerIcons = probe.allNamed(dialog, "dropdownEntryIcon", [])
            .filter(icon => icon.visible)
          probe.kv("printerIcons", printerIcons.length)
          probe.kv("printerIconsArePrinters",
            printerIcons.every(icon => icon.name === "printer"))
          probe.kv("defaultPrinterAccent",
            printerIcons.filter(icon => icon.colorKey === "accent").length)
          probe.kv("printerOverlayExclusive", card !== null && card.enabled === false)
          dialog._choose("P2")

          const rowNames = ["fileManagerPrintMediaRow", "fileManagerPrintOrientationRow",
            "fileManagerPrintColorRow", "fileManagerPrintSidesRow",
            "fileManagerPrintMediaTypeRow", "fileManagerPrintQualityRow",
            "fileManagerPrintPagesPerSheetRow", "fileManagerPrintScalingRow",
            "fileManagerPrintSourceRow", "fileManagerPrintResolutionRow",
            "fileManagerPrintFinishingRow"]
          const rows = rowNames.map(name => probe.findNamed(dialog, name)).filter(row => row !== null)
          const shownRows = rows.filter(row => probe.shown(row))
          probe.kv("optionRows", shownRows.length)
          probe.kv("optionRowsWide", shownRows.every(row => row.width > 100))
          probe.kv("optionRowsTall", shownRows.every(row => row.height > 40
            && Math.abs(row.height - row.implicitHeight) < 0.1))
          probe.kv("singleList", probe.findNamed(dialog, "fileManagerPrintMore") === null)
          probe.kv("advancedRowsVisible",
            probe.shown(probe.findNamed(dialog, "fileManagerPrintScalingRow"))
            && probe.shown(probe.findNamed(dialog, "fileManagerPrintQualityRow")))
          probe.kv("cardStable", card !== null
            && card.height === Math.min(620, fm.window.height - 40))

          const copies = probe.findNamed(dialog, "fileManagerPrintCopies")
          probe.kv("copiesSelectable", copies !== null && copies.input.selectByMouse === true)
          copies?.grabFocus()
          probe.kv("copiesFocused", copies !== null && copies.focused === true)
          dialog.releaseFieldFocus()
          probe.kv("copiesReleased", copies !== null && copies.focused === false)
          probe.kv("copiesWheelBound", dialog.copiesWheelEnabled === true)
          const beforeCopies = Number(dialog.values.copies)
          dialog._stepCopies(1)
          probe.kv("copiesWheelSteps", Number(dialog.values.copies) === beforeCopies + 1)
          dialog._stepCopies(-1)

          dialog.mimeTypes = ["text/plain"]
          probe.kv("textPreviewKind", preview?.kind === "text")
          probe.kv("textDocument", preview !== null && preview.documentTitle === true
            && preview.textParagraphCount >= 3 && preview.textLineCount >= 12
            && preview.textWordCount >= preview.textLineCount * 2)
          probe.kv("textLineVariety", preview !== null
            && new Set(preview.textBlocks.filter(b => b.kind === "line")
              .map(b => b.fill)).size > 1)
          probe.kv("previewMonochrome", preview !== null && preview.monochrome === true
            && String(preview.headingInk) === String(preview.ink))
          dialog._setValue("color", "color")
          probe.kv("previewColorized", preview !== null && preview.monochrome === false
            && String(preview.headingInk) !== String(preview.ink))
          dialog._setValue("color", "monochrome")
          probe.kv("previewDesaturated", preview !== null && preview.monochrome === true
            && String(preview.headingInk) === String(preview.ink))
          probe.kv("previewRounding", preview !== null
            && preview.blockRadius(8) === Math.min(RoundingPolicy.radius, 4))
          // Scaling is schematic but live: Fill grows the document past the
          // paper edge, Fit insets it, Actual size keeps the 1:1 layout, and
          // Automatic paints the may-scale inset. The scale sits on the item
          // every skeleton draws inside, so the choice reads on all of them.
          dialog._setValue("printScaling", "fill")
          probe.kv("scalingFillCovers", preview !== null && preview.documentScale > 1)
          dialog._setValue("printScaling", "fit")
          probe.kv("scalingFitInsets", preview !== null && preview.documentScale < 1)
          dialog._setValue("printScaling", "none")
          probe.kv("scalingActualSize", preview !== null && preview.documentScale === 1)
          dialog._setValue("printScaling", "auto")
          probe.kv("scalingChoiceReactive", preview !== null
            && preview.scaling === "auto" && preview.documentScale !== 1)
          dialog._setValue("printScaling", "auto-fit")
          probe.kv("scalingAutoFit", preview !== null && preview.documentScale < 1)
          dialog._setValue("printScaling", "auto")
          dialog.mimeTypes = ["image/png"]
          probe.kv("imagePreviewKind", preview?.kind === "image")
          dialog._setValue("printScaling", "fit")
          probe.kv("scalingImageFit", preview !== null && preview.kind === "image"
            && preview.documentScale < 1)
          dialog._setValue("printScaling", "auto")
          probe.kv("imagePagesDisabled", pagesField !== null && pagesField.enabled === false)
          probe.kv("imageSidesDisabled", sidesRow !== null && sidesRow.available === false)
          probe.kv("imageDropsRanges", dialog._submissionValues().pageRanges === undefined)
          const imageOrientationRow = probe.findNamed(dialog,
            "fileManagerPrintOrientationRow")
          dialog._openChooser("orientation", imageOrientationRow)
          dialog._choose("4")
          probe.kv("imageLandscapePreview", preview !== null
            && preview.kind === "image" && preview.landscape === true)
          dialog._openChooser("orientation", imageOrientationRow)
          dialog._choose("3")
          dialog.mimeTypes = ["text/plain", "application/pdf"]

          dialog.jobs = [{ id: 101, title: "Report.pdf", state: "processing",
            active: true, sheets: 2 },
          { id: 100, title: "Photo.png", state: "completed", active: false, sheets: 1 }]
          dialog._syncJobs(dialog.jobs)
          const scroll = probe.findNamed(dialog, "fileManagerPrintScroll")
          dialog.openQueue()
          probe.kv("queueRevealOpen", dialog.queueReveal === 1)
          const queuePanel = probe.findNamed(dialog, "fileManagerPrintQueuePanel")
          const queueList = probe.findNamed(dialog, "fileManagerPrintQueueList")
          queueList?.forceActiveFocus()
          probe.kv("queueOpen", dialog.queueOpen)
          probe.kv("queueExclusive", queuePanel !== null && queuePanel.visible
            && card !== null && card.enabled === false)
          const queueScrim = probe.findNamed(dialog, "fileManagerPrintQueueScrim")
          const mediaField = probe.findNamed(dialog, "fileManagerPrintMediaRow")
          const mediaHit = mediaField === null ? null : mediaField.hitArea
          probe.kv("queueScrimHover", queueScrim !== null && queueScrim.hoverEnabled === true)
          probe.kv("queueFieldInert", mediaField !== null && mediaField.enabled === false
            && mediaHit !== null && mediaHit !== undefined
            && mediaHit.hoverEnabled === false)
          probe.kv("queueBlocksFormHover", queueScrim !== null && queueScrim.hoverEnabled
            && mediaField !== null && mediaField.enabled === false
            && mediaHit !== null && mediaHit !== undefined
            && mediaHit.hoverEnabled === false)
          probe.kv("queueFocus", queueList !== null && queueList.activeFocus)
          probe.kv("queueShowsJobs", queueList !== null && queueList.count === 2)
          probe.kv("queueOutsideConfig", scroll !== null
            && probe.findNamed(scroll, "fileManagerPrintJobCancel") === null)
          dialog.closeOverlay()
          probe.kv("queueClosed", !dialog.overlayOpen && card !== null && card.enabled)
          probe.kv("queueRevealClosed", dialog.queueReveal === 0)
          probe.kv("optionsScroll", scroll !== null && scroll.height > 0
            && scroll.contentHeight > 0)
          // Copies and pages belong to one job. They cannot ride the preference
          // write, and the next open starts both from the queue's defaults.
          dialog._setValue("copies", 7)
          dialog._editingRanges("2-3")
          probe.kv("jobValuesBeforeClose", Number(dialog.values.copies) === 7
            && dialog.values.pageRanges === "2-3")
          dialog.close()
          probe.kv("closeDoesNotStoreCopies",
            JSON.stringify(FileManagerApp.prefs.printOptions).indexOf("copies") < 0)

          // Reopen with a landscape default. The preview must not paint a
          // portrait frame while the capability values are still empty, and
          // its first visible frame must already be the landscape skeleton.
          fm._printStatus = {
            available: true, defaultPrinter: "L1",
            printers: [{ name: "L1", formats: ["image/png"] }]
          }
          const tWarmOpen = Date.now()
          fm._openPrintDialog(photo, "main")
          const landscapeDialog = probe.findNamed(fm.window.contentItem,
            "fileManagerPrintDialog")
          // The dialog type tree is already compiled by this point: the warm
          // stamp measures building a second print card, not first use.
          const tWarmBuilt = Date.now()
          probe.kv("reopenStartsClean", landscapeDialog !== null
            && landscapeDialog.values.copies === undefined
            && landscapeDialog.pageRangesDraft === "")
          landscapeDialog?.setPrinters(landscapeDialog._printersRequest, {
            available: true, defaultPrinter: "L1", error: "",
            mimeTypes: ["image/png"],
            printers: [{ name: "L1", displayName: "Landscape", state: "idle",
              default: true, reasons: [], accepting: true, formats: ["image/png"] }]
          })
          const heldPreview = probe.findNamed(landscapeDialog, "fileManagerPrintPreview")
          probe.kv("initialPreviewHeld", heldPreview !== null && !heldPreview.visible)
          landscapeDialog?.setCapabilities(landscapeDialog._capabilityRequest, {
            printer: "L1",
            options: { copies: { min: 1, max: 9, default: 1 },
              media: { values: [{ id: "a4", label: "A4" }], default: "a4" },
              orientation: { values: [{ id: "3", label: "Portrait" },
                { id: "4", label: "Landscape" }], default: "4" } },
            values: { copies: 1, media: "a4", orientation: "4" },
            mediaSizes: { a4: { width: 210, height: 297 } },
            constraints: { sourcesByMedia: {}, typesByMedia: {} }
          })
          probe.kv("reopenCopiesDefault", Number(landscapeDialog.values.copies) === 1)
          const firstPreview = probe.findNamed(landscapeDialog, "fileManagerPrintPreview")
          probe.kv("initialLandscapeReady", firstPreview !== null && firstPreview.visible
            && firstPreview.landscape === true && firstPreview.kind === "image")
          probe.kv("warmBuildMs", tWarmBuilt - tWarmOpen)
          probe.kv("warmReadyMs", Date.now() - tWarmOpen)
          landscapeDialog?.close()

          // Placement with a live overlay: an anchor near the bottom of the
          // surface flips the list above without covering the trigger, and an
          // anchor with room below stays down. A short surface caps the panel
          // to the side it uses instead of spilling onto the trigger.
          const edgeAnchor = Qt.createQmlObject(
            'import QtQuick; Rectangle { width: 220; height: 36 }', probe)
          edgeAnchor.x = 80
          edgeAnchor.y = 740
          const edgeDrop = Qt.createQmlObject('import qs.common; Dropdown {}', probe)
          edgeDrop.width = probe.width
          edgeDrop.height = probe.height
          edgeDrop.entries = [{ id: "a", label: "A" }, { id: "b", label: "B" },
            { id: "c", label: "C" }, { id: "d", label: "D" }]
          edgeDrop.show(edgeAnchor)
          probe.kv("edgeSide", edgeDrop._place.side)
          probe.kv("edgeClear", edgeDrop._place.y + edgeDrop._place.height
            <= edgeAnchor.y - edgeDrop.gap)
          edgeDrop.close()
          edgeAnchor.y = 320
          edgeDrop.show(edgeAnchor)
          probe.kv("downSide", edgeDrop._place.side)
          probe.kv("downClear", edgeDrop._place.y
            >= edgeAnchor.y + edgeAnchor.height + edgeDrop.gap)
          edgeDrop.close()

          const shortBox = Qt.createQmlObject(
            'import QtQuick; Item { width: 400; height: 200 }', probe)
          const shortAnchor = Qt.createQmlObject(
            'import QtQuick; Rectangle { width: 180; height: 36 }', shortBox)
          shortAnchor.y = 150
          const shortDrop = Qt.createQmlObject('import qs.common; Dropdown {}', shortBox)
          shortDrop.width = shortBox.width
          shortDrop.height = shortBox.height
          shortDrop.entries = [{ id: "a", label: "A" }, { id: "b", label: "B" },
            { id: "c", label: "C" }, { id: "d", label: "D" }, { id: "e", label: "E" },
            { id: "f", label: "F" }, { id: "g", label: "G" }, { id: "h", label: "H" },
            { id: "i", label: "I" }, { id: "j", label: "J" }]
          shortDrop.show(shortAnchor)
          probe.kv("shortSide", shortDrop._place.side)
          probe.kv("shortClear", shortDrop._place.y + shortDrop._place.height
            <= shortAnchor.y - shortDrop.gap)
          probe.kv("shortCapped", shortDrop._place.height <= 132)
          shortDrop.close()
          edgeDrop.destroy()
          edgeAnchor.destroy()
          shortDrop.destroy()
          shortAnchor.destroy()
          shortBox.destroy()
        }
      } catch (e) {
        probe.kv("error", e)
      }
      console.log("##DONE##")
    }
  }
}
