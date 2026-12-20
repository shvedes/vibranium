pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The "Print as..." configuration surface. The host owns backend access; this
// dialog owns only the captured target and the values currently shown. Every
// capability, supported value and constraint comes from the backend, so a
// printer that does not advertise an option never gets a row for it.
//
// Requests carry a serial. A reply for a printer that has since been replaced,
// or for a dialog that has been dismissed, is ignored before it can touch the
// values belonging to the current printer.
FocusScope {
  id: dialog

  objectName: "fileManagerPrintDialog"

  // Captured at open and never derived from the listing again.
  property var targetPaths: []
  property string targetLabel: ""
  property string preferredPrinter: ""

  property bool opened: false
  property real reveal: 0

  property var printers: []
  property var mimeTypes: []
  property string defaultPrinter: ""
  property string printer: ""

  property var capability: ({})
  property var options: ({})
  property var values: ({})
  property var constraints: ({})

  property bool loadingPrinters: false
  property bool loadingCapabilities: false
  property string loadError: ""
  property bool submitting: false
  property string submitError: ""
  // The queue the in-flight request was sent to. A printer change while the
  // reply is pending must not relabel the accepted job.
  property string _submitPrinter: ""

  property var jobs: []
  property bool loadingJobs: false
  property string jobsError: ""
  property int cancellingJob: 0

  property string pageRangesDraft: ""

  // Choice overlay. The shared Dropdown owns its own open state; the dialog
  // only names which option the list is currently serving, so its bound model
  // and heading stay reactive while it is open.
  readonly property bool chooserOpen: chooserDrop.open
  property string chooserKey: ""
  readonly property string chooserTitle: dialog._optionTitle(dialog.chooserKey)

  // The queue is its own nested surface now; the configuration pane keeps no
  // job section. One flag at a time: opening either surface closes the other.
  property bool queueOpen: false
  // The queue's reveal follows the same edges as the card's: open lands at 1,
  // dismissal at 0, and the panel stays mapped until the fade-out ends.
  property real queueReveal: 0
  readonly property bool overlayOpen: dialog.chooserOpen || dialog.queueOpen
    || dialog.queueReveal > 0.001

  Behavior on queueReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  // Relative widths of the placeholder lines inside the loading controls.
  // One entry per row, in the same rhythm as the controls they stand in for.
  readonly property var skeletonWidths: [0.42, 0.24, 0.5, 0.34, 0.3, 0.38, 0.46]

  property int _requestSerial: 0
  property int _printersRequest: 0
  property int _capabilityRequest: 0
  property int _jobsRequest: 0
  property int _submitRequest: 0
  property int _cancelRequest: 0

  readonly property bool available: dialog.printers.length > 0
  readonly property bool printerSupported: dialog._printerUsable(
    dialog._printerRecord(dialog.printer))
  readonly property bool ready: dialog.opened && dialog.printer !== ""
    && dialog.options.copies !== undefined && dialog.loadError === ""
  // The preview waits for the capability reply. Presenting a skeleton while
  // `values` is still empty would paint Portrait first and flip to the stored
  // orientation after the reply lands.
  readonly property bool previewReady: dialog.opened
    && dialog.values !== null && dialog.values !== undefined
    && Object.keys(dialog.values).length > 0
  // Capability-dependent controls appear only once the reply is valid and the
  // chosen queue can take this selection. Until then the skeleton occupies
  // their layout, so the card never shows a control built from a guessed or
  // stale capability.
  readonly property bool configReady: dialog.opened && dialog.printer !== ""
    && dialog.previewReady && dialog.printerSupported && dialog.loadError === ""
  readonly property bool configLoading: dialog.opened && dialog.loadError === ""
    && !dialog.configReady
  // A monochrome queue paints the preview in grays; color mode restores the
  // accent-bearing skeletons. The value comes from the capability reply, so
  // the preview follows the same reactive source as the Color row.
  readonly property bool monochrome: {
    const mode = String(dialog.values.color ?? "").toLowerCase()
    return mode === "monochrome" || mode === "mono" || mode === "grayscale"
  }
  readonly property bool rangeValid: !dialog._optionApplicable("pageRanges")
    || dialog._rangeValid(dialog.pageRangesDraft)
  readonly property bool canSubmit: dialog.ready && dialog.printerSupported
    && !dialog.submitting && dialog.rangeValid
  // The scrollbar keeps its own reserved column, so row widths never change
  // when the thumb appears.
  readonly property real scrollGutter: printScrollBar.width + Ui.s

  // Both are derived from the captured MIME list: the preview picks one
  // skeleton, and the applicability gate removes options a single-page image
  // cannot use.
  readonly property bool imageOnly: dialog.mimeTypes.length > 0
    && dialog.mimeTypes.every(mime => String(mime).toLowerCase().startsWith("image/"))
  readonly property bool pdfSelection: dialog.mimeTypes.some(mime => {
    const value = String(mime).toLowerCase()
    return value === "application/pdf" || value === "application/postscript"
  })
  readonly property bool landscape: String(dialog.values.orientation ?? "") === "4"
    || String(dialog.values.orientation ?? "") === "5"
  readonly property real portraitAspect: dialog._mediaAspect()
  readonly property bool copiesWheelEnabled: copiesWheel.enabled

  signal printersRequested(int requestId, var paths)
  signal capabilitiesRequested(int requestId, string printer)
  signal jobsRequested(int requestId, string printer)
  signal submitRequested(int requestId, string printer, var options)
  signal cancelJobRequested(int requestId, string printer, int jobId)
  signal preferenceChanged(string printer, var values)
  signal submitted(string printer, int documents)
  signal closed()
  signal activationRequested()

  visible: dialog.opened || dialog.reveal > 0.001
  focus: dialog.visible

  Behavior on reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onRevealChanged: {
    if (!dialog.opened && dialog.reveal <= 0.001) dialog._reset()
  }

  function open(spec) {
    const paths = Array.isArray(spec?.paths) ? spec.paths.slice() : []
    if (paths.length === 0) return false
    dialog._reset()
    dialog.targetPaths = paths
    dialog.targetLabel = String(spec?.label ?? "")
    dialog.preferredPrinter = String(spec?.preferred ?? "")
    dialog.opened = true
    dialog.reveal = 1
    dialog.queueOpen = false
    dialog.queueReveal = 0
    chooserDrop.close()
    dialog.loadingPrinters = true
    dialog._printersRequest = ++dialog._requestSerial
    dialog.printersRequested(dialog._printersRequest, paths)
    Qt.callLater(dialog.forceActiveFocus)
    return true
  }

  function close() {
    if (!dialog.opened) return
    dialog._persist()
    dialog.opened = false
    dialog.reveal = 0
    dialog.queueOpen = false
    dialog.queueReveal = 0
    chooserDrop.close()
    dialog.submitError = ""
    dialog.closed()
  }

  // Runs on every open, so the previous card's copies and page ranges cannot
  // leak into the next job even though the dialog instance stays warm.
  function _reset() {
    dialog.printers = []
    dialog.mimeTypes = []
    dialog.defaultPrinter = ""
    dialog.printer = ""
    dialog.capability = ({})
    dialog.options = ({})
    dialog.values = ({})
    dialog.constraints = ({})
    dialog.loadError = ""
    dialog.submitError = ""
    dialog.loadingPrinters = false
    dialog.loadingCapabilities = false
    dialog.loadingJobs = false
    dialog.jobsError = ""
    dialog.jobs = []
    dialog.cancellingJob = 0
    dialog.submitting = false
    dialog.submitError = ""
    dialog._submitPrinter = ""
    dialog.pageRangesDraft = ""
    dialog.queueOpen = false
    dialog.queueReveal = 0
    dialog.chooserKey = ""
    chooserDrop.close()
    jobModel.clear()
  }

  // ------------------------------------------------------------- host replies

  function setPrinters(requestId, result) {
    if (requestId !== dialog._printersRequest || !dialog.opened) return
    dialog.loadingPrinters = false
    dialog.printers = Array.isArray(result.printers) ? result.printers : []
    dialog.mimeTypes = Array.isArray(result.mimeTypes) ? result.mimeTypes : []
    dialog.defaultPrinter = String(result.defaultPrinter ?? "")
    if (result.available !== true) {
      dialog.loadError = String(result.error ?? "Printing is not available")
      return
    }
    if (dialog.printers.length === 0) {
      dialog.loadError = "No printers are available"
      return
    }
    const supported = p => dialog._printerUsable(p)
    const preferred = dialog.printers.find(p => p.name === dialog.preferredPrinter && supported(p))
    const fallback = dialog.printers.find(p => p.name === dialog.defaultPrinter && supported(p))
    const first = dialog.printers.find(p => supported(p))
    const chosen = preferred ?? fallback ?? first ?? dialog.printers[0]
    if (chosen) dialog._selectPrinter(String(chosen.name))
  }

  function setPrintersError(requestId, message) {
    if (requestId !== dialog._printersRequest || !dialog.opened) return
    dialog.loadingPrinters = false
    dialog.loadError = String(message ?? "Could not read the printers")
  }

  function setCapabilities(requestId, result) {
    if (requestId !== dialog._capabilityRequest || !dialog.opened) return
    if (String(result.printer ?? "") !== dialog.printer) return
    dialog.loadingCapabilities = false
    if (result.options === undefined) {
      dialog.loadError = String(result.error ?? "Could not read this printer's capabilities")
      return
    }
    if (result.printable === false) {
      dialog.loadError = "This printer cannot accept the selected documents"
      return
    }
    dialog.loadError = ""
    dialog.capability = result
    dialog.options = result.options ?? ({})
    dialog.values = Object.assign({}, result.values ?? {})
    dialog.constraints = result.constraints ?? ({})
    dialog.pageRangesDraft = ""
    dialog._applyMediaConstraints()
  }

  function setCapabilitiesError(requestId, message) {
    if (requestId !== dialog._capabilityRequest || !dialog.opened) return
    dialog.loadingCapabilities = false
    dialog.loadError = String(message ?? "Could not read this printer's capabilities")
  }

  function setJobs(requestId, result) {
    if (requestId !== dialog._jobsRequest || !dialog.opened) return
    if (String(result.printer ?? "") !== dialog.printer) return
    dialog.loadingJobs = false
    dialog.jobsError = ""
    dialog.jobs = Array.isArray(result.jobs) ? result.jobs : []
    dialog._syncJobs(dialog.jobs)
  }

  function setJobsError(requestId, message) {
    if (requestId !== dialog._jobsRequest || !dialog.opened) return
    dialog.loadingJobs = false
    dialog.jobsError = String(message ?? "Could not read the print queue")
  }

  function setSubmitted(requestId, result) {
    if (requestId !== dialog._submitRequest || !dialog.opened) return
    dialog.submitting = false
    if (result.jobId === undefined) {
      dialog._submitPrinter = ""
      dialog.submitError = String(result.error ?? "The print job was not accepted")
      return
    }
    const documents = Number(result.documents ?? dialog.targetPaths.length)
    const printer = dialog._submitPrinter !== "" ? dialog._submitPrinter : dialog.printer
    dialog._submitPrinter = ""
    dialog._persist()
    dialog.submitted(printer, documents)
    dialog.close()
  }

  function setSubmitError(requestId, message) {
    if (requestId !== dialog._submitRequest || !dialog.opened) return
    dialog.submitting = false
    dialog.submitError = String(message ?? "The print job was not accepted")
  }

  function setCancelled(requestId, printer, jobId, message) {
    if (requestId !== dialog._cancelRequest || !dialog.opened) return
    if (printer !== dialog.printer || Number(jobId) !== dialog.cancellingJob) return
    dialog.cancellingJob = 0
    if (String(message ?? "") !== "") {
      dialog.jobsError = String(message)
      return
    }
    dialog._requestJobs()
  }

  // ------------------------------------------------------------------ target

  function _escapeHtml(value) {
    return String(value ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;")
      .replace(/>/g, "&gt;").replace(/"/g, "&quot;")
  }

  function _titleHtml() {
    const accent = String(Ui.solid("accent")).replace(/"/g, "")
    return "Print <font color=\"" + accent + "\">"
      + dialog._escapeHtml(dialog.targetLabel) + "</font>"
  }

  // Millimetres for the selected media. The backend supplies parsed ratios;
  // the id fallback keeps the preview useful for a queue that omits sizes and
  // for the capability fixtures used by the QML probe.
  function _mediaAspect() {
    let width = 210
    let height = 297
    const media = String(dialog.values.media ?? "")
    const sizes = dialog.capability.mediaSizes
    const entry = sizes ? sizes[media] : undefined
    if (entry !== undefined && Number(entry.width) > 0 && Number(entry.height) > 0) {
      width = Number(entry.width)
      height = Number(entry.height)
    } else {
      const match = media.match(/(\d+(?:\.\d+)?)x(\d+(?:\.\d+)?)(mm|in|cm)/)
      if (match !== null) {
        const factor = match[3] === "in" ? 25.4 : (match[3] === "cm" ? 10 : 1)
        width = Number(match[1]) * factor
        height = Number(match[2]) * factor
      }
    }
    return width / height
  }

  // A single-page image cannot use page ranges, imposition, duplex or
  // finishing. The field stays visible so its disabled state explains itself;
  // its stored value is never sent for that selection.
  function _optionApplicable(key) {
    if (dialog.options[key] === undefined) return false
    if (key === "pageRanges" || key === "pagesPerSheet" || key === "sides"
        || key === "finishings") {
      return !dialog.imageOnly
    }
    return true
  }

  function _optionReason(key) {
    if (dialog.imageOnly && (key === "pageRanges" || key === "pagesPerSheet"
        || key === "sides" || key === "finishings")) {
      return "Not applicable to images"
    }
    return ""
  }

  function _summary() {
    const bits = []
    const count = dialog.targetPaths.length
    bits.push(String(count) + (count === 1 ? " document" : " documents"))
    if (dialog.printer !== "") bits.push(dialog._printerDisplay(dialog.printer))
    if (dialog.options.media !== undefined) bits.push(dialog._choiceLabel("media"))
    if (dialog.options.copies !== undefined) bits.push(String(dialog.values.copies ?? 1) + "×")
    if (dialog.options.sides !== undefined && dialog._optionApplicable("sides")) {
      bits.push(dialog._choiceLabel("sides"))
    }
    return bits.join(" · ")
  }

  // ------------------------------------------------------------ printer facts

  function _printerRecord(name) {
    return dialog.printers.find(p => String(p.name) === String(name)) ?? null
  }

  function _printerUsable(printerRecord) {
    return dialog._printerSupports(printerRecord)
      && printerRecord.accepting !== false
  }

  function _printerSupports(printerRecord) {
    if (!printerRecord || dialog.mimeTypes.length === 0) return false
    const formats = Array.isArray(printerRecord.formats) ? printerRecord.formats : []
    if (formats.length === 0) return false
    for (const mime of dialog.mimeTypes) {
      let accepted = false
      for (const format of formats) {
        const value = String(format).toLowerCase()
        const target = String(mime).toLowerCase()
        if (value === "application/octet-stream" || value === "application/vnd.cups-raw"
            || value === target) {
          accepted = true
          break
        }
        if (value.endsWith("/*") && target.startsWith(value.slice(0, -1))) {
          accepted = true
          break
        }
      }
      if (!accepted) return false
    }
    return true
  }

  function _printerDisplay(name) {
    const record = dialog._printerRecord(name)
    if (record === null) return ""
    return String(record.displayName || record.name || "")
  }

  function _printerDetail(name) {
    const record = dialog._printerRecord(name)
    if (record === null) return ""
    const bits = []
    const state = String(record.state ?? "")
    if (state !== "") bits.push(state.charAt(0).toUpperCase() + state.slice(1))
    if (record.default === true) bits.push("Default")
    if (!dialog._printerSupports(record)) bits.push("Cannot print this selection")
    else if (record.accepting === false) bits.push("Not accepting jobs")
    const reasons = Array.isArray(record.reasons) ? record.reasons : []
    if (reasons.length > 0) bits.push(reasons.join(", "))
    return bits.join(" · ")
  }

  // The row's secondary line. Loading and errors use it too, so the printer
  // field never grows a second line that pushes the rest of the form down.
  function _printerStatus() {
    if (dialog.loadError !== "") return dialog.loadError
    if (dialog.loadingPrinters) return "Reading printers…"
    if (dialog.loadingCapabilities) return "Reading printer capabilities…"
    if (dialog.printer === "") return ""
    return dialog._printerDetail(dialog.printer)
  }

  function _selectPrinter(name) {
    const next = String(name ?? "")
    if (next === "" || next === dialog.printer || dialog.submitting) return
    if (dialog.printer !== "" && dialog.options.copies !== undefined) dialog._persist()
    dialog.printer = next
    dialog.capability = ({})
    dialog.options = ({})
    dialog.values = ({})
    dialog.constraints = ({})
    dialog.loadError = ""
    dialog.submitError = ""
    dialog.pageRangesDraft = ""
    // A printer whose format list cannot accept the captured documents, or
    // which is rejecting jobs, gets no configuration controls; choosing it
    // only explains why.
    const nextRecord = dialog._printerRecord(next)
    if (!dialog._printerSupports(nextRecord)) {
      dialog.loadingCapabilities = false
      dialog.loadError = "This printer cannot accept the selected documents"
      dialog._requestJobs()
      return
    }
    if (nextRecord.accepting === false) {
      dialog.loadingCapabilities = false
      dialog.loadError = "This printer is not accepting jobs"
      dialog._requestJobs()
      return
    }
    dialog.loadingCapabilities = true
    dialog._capabilityRequest = ++dialog._requestSerial
    dialog.capabilitiesRequested(dialog._capabilityRequest, next)
    dialog._requestJobs()
  }

  // --------------------------------------------------------------- job queue

  function _requestJobs() {
    if (dialog.printer === "") return
    dialog.loadingJobs = true
    dialog.jobsError = ""
    dialog._jobsRequest = ++dialog._requestSerial
    dialog.jobsRequested(dialog._jobsRequest, dialog.printer)
  }

  function _cancelJob(jobId) {
    if (dialog.cancellingJob !== 0 || dialog.printer === "") return
    dialog.cancellingJob = Number(jobId)
    dialog._cancelRequest = ++dialog._requestSerial
    dialog.cancelJobRequested(dialog._cancelRequest, dialog.printer, Number(jobId))
  }

  function _jobDetail(job) {
    const bits = []
    const state = String(job.state ?? "")
    if (state !== "") bits.push(state.charAt(0).toUpperCase() + state.slice(1))
    const sheets = Number(job.sheets)
    if (Number.isFinite(sheets) && sheets >= 0)
      bits.push(sheets + (sheets === 1 ? " sheet" : " sheets"))
    if (Array.isArray(job.reasons) && job.reasons.length > 0)
      bits.push(String(job.reasons[0]))
    return bits.join(" · ")
  }

  function _syncJobs(rows) {
    const active = rows.filter(job => job.active === true)
    const finished = rows.filter(job => job.active !== true).slice(0, 4)
    const wanted = active.concat(finished)
    const ids = wanted.map(job => String(job.id))
    for (let i = jobModel.count - 1; i >= 0; i--) {
      if (!ids.includes(String(jobModel.get(i).jobId))) jobModel.remove(i)
    }
    for (let i = 0; i < wanted.length; i++) {
      const job = wanted[i]
      const fields = {
        jobId: String(job.id),
        title: String(job.title ?? ("Job " + String(job.id))),
        detail: dialog._jobDetail(job),
        active: job.active === true,
        failed: String(job.state ?? "") === "canceled" || String(job.state ?? "") === "aborted"
      }
      let at = -1
      for (let j = i; j < jobModel.count; j++) {
        if (String(jobModel.get(j).jobId) === fields.jobId) { at = j; break }
      }
      if (at < 0) {
        jobModel.insert(i, fields)
        continue
      }
      if (at !== i) jobModel.move(at, i, 1)
      const live = jobModel.get(i)
      for (const key of ["title", "detail", "active", "failed"]) {
        if (live[key] !== fields[key]) jobModel.setProperty(i, key, fields[key])
      }
    }
  }

  // --------------------------------------------------------------- options

  function _setValue(key, value) {
    const next = Object.assign({}, dialog.values)
    next[key] = value
    dialog.values = next
    if (key === "media") dialog._applyMediaConstraints()
  }

  function _choiceVisible(key) {
    const option = dialog.options[key]
    return option !== undefined && Array.isArray(option.values) && option.values.length > 1
  }

  function _filteredChoices(key) {
    const option = dialog.options[key]
    if (option === undefined || !Array.isArray(option.values)) return []
    if (key !== "source" && key !== "mediaType") return option.values
    const media = String(dialog.values.media ?? "")
    const map = key === "source" ? dialog.constraints.sourcesByMedia
      : dialog.constraints.typesByMedia
    const allowed = map ? map[media] : undefined
    if (!Array.isArray(allowed) || allowed.length === 0) return option.values
    const ids = allowed.map(value => String(value))
    const filtered = option.values.filter(entry => ids.includes(String(entry.id)))
    return filtered.length > 0 ? filtered : option.values
  }

  function _choiceLabel(key) {
    const current = String(dialog.values[key] ?? "")
    const list = dialog._filteredChoices(key)
    const found = list.find(entry => String(entry.id) === current)
    return found ? String(found.label) : (current !== "" ? current : "Not available")
  }

  // A media switch can invalidate a tray or media type. The list the backend
  // marked as allowed for this media wins; when it marks none, the printer's
  // flat list remains applicable.
  function _applyMediaConstraints() {
    const media = String(dialog.values.media ?? "")
    if (media === "") return
    const next = Object.assign({}, dialog.values)
    let changed = false
    for (const key of ["source", "mediaType"]) {
      const option = dialog.options[key]
      if (option === undefined || !Array.isArray(option.values)) continue
      const current = String(next[key] ?? "")
      if (current === "") continue
      const list = dialog._filteredChoices(key)
      if (list.length === 0) continue
      if (!list.some(entry => String(entry.id) === current)) {
        next[key] = String(list[0].id)
        changed = true
      }
    }
    if (changed) dialog.values = next
  }

  function _setCopies(text) {
    const raw = String(text ?? "").trim()
    if (raw === "") return
    const number = Number(raw)
    if (!Number.isFinite(number)) return
    const option = dialog.options.copies
    const minimum = Number(option?.min ?? 1)
    const maximum = Number(option?.max ?? 999)
    const clamped = Math.max(minimum, Math.min(maximum, Math.round(number)))
    if (clamped !== Number(dialog.values.copies)) dialog._setValue("copies", clamped)
  }

  // Wheel step, clamped to the capability range. `option.default` covers a
  // queue that reports no current value while the field shows its fallback.
  function _stepCopies(delta) {
    const option = dialog.options.copies
    if (option === undefined || delta === 0) return
    const minimum = Number(option.min ?? 1)
    const maximum = Number(option.max ?? 999)
    const current = Number(dialog.values.copies)
    const base = Number.isFinite(current) ? current : Number(option.default ?? 1)
    const next = Math.max(minimum, Math.min(maximum, base + (delta > 0 ? 1 : -1)))
    if (next !== current) dialog._setValue("copies", next)
  }

  function _rangeValid(text) {
    const value = String(text ?? "").trim()
    if (value === "") return true
    if (!/^\d+(\s*-\s*\d+)?(\s*,\s*\d+(\s*-\s*\d+)?)*$/.test(value)) return false
    // Syntax alone would accept "4-2". A range whose end precedes its start
    // is refused here so the backend never has to guess.
    for (const part of value.split(",")) {
      const bounds = part.trim().split("-")
      const first = Number(bounds[0])
      if (!Number.isInteger(first) || first < 1) return false
      if (bounds.length === 2) {
        const last = Number(bounds[1])
        if (!Number.isInteger(last) || last < first) return false
      }
    }
    return true
  }

  function _editingRanges(text) {
    dialog.pageRangesDraft = String(text ?? "")
    dialog._setValue("pageRanges", dialog.pageRangesDraft.trim())
  }

  // Copies and page ranges describe one job, not a preference: they are never
  // stored, and reopening the card starts both from the queue's defaults.
  function _persistedValues() {
    const keys = ["collate", "media", "mediaType", "source", "orientation",
      "color", "sides", "quality", "resolution", "pagesPerSheet", "printScaling",
      "finishings"]
    const out = {}
    for (const key of keys) {
      if (dialog.options[key] === undefined) continue
      out[key] = dialog.values[key]
    }
    return out
  }

  function _persist() {
    if (dialog.printer === "" || dialog.options.copies === undefined) return
    dialog.preferenceChanged(dialog.printer, dialog._persistedValues())
  }

  function _submissionValues() {
    const out = {}
    for (const key of Object.keys(dialog.values)) {
      if (dialog._optionApplicable(key)) out[key] = dialog.values[key]
    }
    return out
  }

  function _submit() {
    if (!dialog.canSubmit) return
    dialog.submitError = ""
    dialog.submitting = true
    dialog._submitPrinter = dialog.printer
    dialog._persist()
    dialog._submitRequest = ++dialog._requestSerial
    dialog.submitRequested(dialog._submitRequest, dialog.printer,
      dialog._submissionValues())
  }

  function openQueue() {
    if (dialog.printer === "") return
    chooserDrop.close()
    dialog.queueOpen = true
    dialog.queueReveal = 1
    dialog._requestJobs()
    Qt.callLater(function() {
      queuePanel.forceActiveFocus()
      queueList.forceActiveFocus()
    })
  }

  function closeOverlay() {
    if (!dialog.overlayOpen) return
    dialog.queueOpen = false
    dialog.queueReveal = 0
    chooserDrop.close()
    Qt.callLater(dialog.forceActiveFocus)
  }

  function releaseFieldFocus() {
    copiesField.releaseFocus()
    rangesField.releaseFocus()
  }

  // The shared list is opened by the field that owns the trigger; this name
  // only tells its bound model and selection which option it is serving.
  function _openChooser(key, field) {
    if (field === null || field === undefined) return
    if (key !== "printer" && !dialog._optionApplicable(key)) return
    if (key === "printer" && dialog.submitting) return
    dialog.chooserKey = key
    dialog.queueOpen = false
    dialog.queueReveal = 0
    chooserDrop.show(field.controlItem)
  }

  // The list model is a binding, not a snapshot: a printer reply or a media
  // constraint that lands while the list is open updates the rows in place.
  function _chooserEntries() {
    if (dialog.chooserKey === "printer") return dialog._printerChoices()
    if (dialog.chooserKey === "") return []
    return dialog._filteredChoices(dialog.chooserKey).map(entry => ({
      id: String(entry.id),
      label: String(entry.label ?? entry.id),
      detail: "",
      disabled: false
    }))
  }

  function _printerChoices() {
    return dialog.printers.map(record => ({
      id: String(record.name),
      label: String(record.displayName || record.name || ""),
      detail: dialog._printerDetail(record.name),
      disabled: !dialog._printerUsable(record),
      icon: "printer",
      default: record.default === true
    }))
  }

  function _chooserCurrent() {
    if (dialog.chooserKey === "printer") return dialog.printer
    if (dialog.chooserKey === "") return ""
    return String(dialog.values[dialog.chooserKey] ?? "")
  }

  function _optionTitle(key) {
    switch (key) {
    case "media": return "Paper size"
    case "mediaType": return "Media type"
    case "source": return "Paper source"
    case "orientation": return "Orientation"
    case "color": return "Color"
    case "sides": return "Two-sided"
    case "quality": return "Print quality"
    case "resolution": return "Resolution"
    case "pagesPerSheet": return "Pages per sheet"
    case "printScaling": return "Scaling"
    case "finishings": return "Finishing"
    default: return key
    }
  }

  function _choose(id) {
    const entry = dialog._chooserEntries().find(item => item.id === String(id))
    if (!entry || entry.disabled) return
    if (dialog.chooserKey === "printer") dialog._selectPrinter(entry.id)
    else dialog._setValue(dialog.chooserKey, entry.id)
    dialog.closeOverlay()
  }

  function _keyPressed(event) {
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      if (dialog.overlayOpen) dialog.closeOverlay()
      else dialog.close()
    }
  }

  Keys.onPressed: event => dialog._keyPressed(event)

  ListModel { id: jobModel }

  Rectangle {
    anchors.fill: parent
    opacity: dialog.reveal
    color: "#7A000000"

    MouseArea {
      anchors.fill: parent
      enabled: dialog.opened
      acceptedButtons: Qt.AllButtons
      onClicked: dialog.close()
      onWheel: wheel => { wheel.accepted = true }
    }
  }

  Rectangle {
    id: card

    objectName: "fileManagerPrintCard"
    opacity: dialog.reveal
    scale: 0.97 + 0.03 * dialog.reveal
    transformOrigin: Item.Center
    transform: Translate { y: 8 * (1 - dialog.reveal) }
    anchors.centerIn: parent
    width: Math.min(900, parent.width - 40)
    height: Math.min(620, parent.height - 40)
    radius: RoundingPolicy.radius
    color: Ui.solid("background_1")
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    clip: true
    enabled: !dialog.overlayOpen

    MouseArea {
      anchors.fill: parent
      onClicked: dialog.releaseFieldFocus()
      onWheel: wheel => { wheel.accepted = true }
    }

    // --------------------------------------------------------------- header
    Item {
      id: header

      objectName: "fileManagerPrintHeader"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      height: 52

      Text {
        id: title

        objectName: "fileManagerPrintTitle"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.leftMargin: Ui.l
        anchors.rightMargin: Ui.l
        anchors.verticalCenter: parent.verticalCenter
        text: dialog._titleHtml()
        textFormat: Text.RichText
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontCardTitle
        font.bold: true
        elide: Text.ElideRight
      }

      Divider {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        color: Ui.tint("foreground_1", 0.10)
      }
    }

    // ----------------------------------------------------------------- body
    Item {
      id: body

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: header.bottom
      anchors.bottom: footer.top
      anchors.leftMargin: Ui.l
      anchors.rightMargin: Ui.l
      anchors.topMargin: Ui.m
      anchors.bottomMargin: Ui.m

      Rectangle {
        id: previewPane

        objectName: "fileManagerPrintPreviewPane"
        width: Math.round((body.width - Ui.l) * 0.45)
        height: body.height
        radius: RoundingPolicy.radius
        color: Ui.solid("background_0")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.07)

        FileManagerPrintPreview {
          anchors.fill: parent
          anchors.margins: Ui.s
          visible: dialog.previewReady
          kind: dialog.imageOnly ? "image" : (dialog.pdfSelection ? "pdf" : "text")
          landscape: dialog.landscape
          portraitAspect: dialog.portraitAspect
          // The preview follows the same capability value as the Color row:
          // choosing monochrome restores the gray skeleton, choosing color
          // repaints it from the live value. Scaling comes from its own live
          // choice, so Fit, Fill and Actual size read on every skeleton.
          monochrome: dialog.monochrome
          scaling: String(dialog.values.printScaling ?? "")
        }
      }

      Item {
        id: configPane

        objectName: "fileManagerPrintConfigPane"
        x: previewPane.width + Ui.l
        width: body.width - x
        height: body.height

        Flickable {
          id: printScroll

          objectName: "fileManagerPrintScroll"
          anchors.fill: parent
          anchors.rightMargin: dialog.scrollGutter
          clip: true
          contentWidth: width
          contentHeight: form.implicitHeight + Ui.s
          boundsBehavior: Flickable.StopAtBounds

          // Empty pane space belongs to the popup, not to a control: a click
          // clears the caret without closing the dialog or touching a value.
          // Declared behind the form so every control keeps its own pointer
          // handling, and inside the Flickable so a drag still scrolls instead
          // of pressing the background.
          MouseArea {
            objectName: "fileManagerPrintScrollBackground"
            width: printScroll.width
            height: Math.max(printScroll.height, form.implicitHeight)
            onClicked: dialog.releaseFieldFocus()
          }

          Column {
            id: form

            width: printScroll.width
            spacing: Ui.l

            // Printer selection with its live state on the same line. The
            // status is the row's secondary text, so a change never adds a
            // line to the form. This row stays rendered while a read fails,
            // because it is where the reason is shown.
            DropdownField {
              id: printerRow

              objectName: "fileManagerPrintPrinterRow"
              width: form.width
              label: "Printer"
              help: "The printer that receives this job."
              helpObjectName: "fileManagerPrintFieldHelp"
              value: dialog._printerDisplay(dialog.printer)
              detail: dialog._printerStatus()
              detailError: dialog.loadError !== ""
              leadingIcon: "printer"
              leadingIconAccent: dialog._printerRecord(dialog.printer)?.default === true
              available: dialog.printers.length > 0
              dropdown: chooserDrop
              onActivated: dialog._openChooser("printer", printerRow)
            }

            // Every option the queue advertises lives in this one list. The
            // rows are ordered by how often they change, and each row gates
            // itself on the capability that advertises it, so a queue without
            // an option has no row for it and no gap where one would be.
            // Until the capability reply is valid the skeleton below holds
            // this layout instead.
            Column {
              id: configControls

              objectName: "fileManagerPrintConfigControls"
              width: form.width
              spacing: Ui.l
              visible: dialog.configReady
              opacity: dialog.configReady ? 1 : 0

              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
              }

              // Copies. The whole width is editable and the wheel steps the
              // value; pressing the field gives the native input the caret and
              // mouse selection.
              Item {
                id: copiesItem

                width: form.width
                visible: dialog.options.copies !== undefined
                height: visible ? copiesLabel.height + Ui.s + copiesField.height : 0

                FieldLabel {
                  id: copiesLabel

                  width: parent.width
                  text: "Copies"
                  help: "How many copies of each document to print."
                  helpObjectName: "fileManagerPrintFieldHelp"
                }

                InputField {
                  id: copiesField

                  objectName: "fileManagerPrintCopies"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: copiesLabel.bottom
                  anchors.topMargin: Ui.s
                  height: 36
                  fontSize: Ui.fontS
                  fieldColor: Ui.tint("foreground_0", 0.035)
                  placeholder: "1"
                  clearable: false
                  value: String(dialog.values.copies ?? "1")
                  onEdited: text => dialog._setCopies(text)
                  onEscaped: dialog.close()

                  Component.onCompleted: input.selectByMouse = true
                }

                WheelHandler {
                  id: copiesWheel

                  objectName: "fileManagerPrintCopiesWheel"
                  enabled: dialog.options.copies !== undefined
                  onWheel: wheel => {
                    if (wheel.angleDelta.y === 0) return
                    dialog._stepCopies(wheel.angleDelta.y > 0 ? 1 : -1)
                    wheel.accepted = true
                  }
                }
              }

              Item {
                width: form.width
                visible: dialog.options.collate !== undefined
                  && Number(dialog.values.copies) > 1
                height: visible ? 36 : 0

                FieldLabel {
                  anchors.left: parent.left
                  anchors.right: collateToggle.left
                  anchors.rightMargin: Ui.s
                  anchors.verticalCenter: parent.verticalCenter
                  text: "Collate copies"
                  help: "Keep each copy in page order when printing several copies."
                  helpObjectName: "fileManagerPrintFieldHelp"
                }

                Toggle {
                  id: collateToggle

                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  checked: dialog.values.collate === true
                  animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
                  onToggled: checked => dialog._setValue("collate", checked)
                }
              }

              // Pages. A single-page image selection greys the whole field and
              // the value is omitted from the submitted job.
              Item {
                id: rangesItem

                width: form.width
                visible: dialog.options.pageRanges !== undefined
                height: visible
                  ? rangesLabel.height + Ui.s + rangesField.height
                  : 0

                FieldLabel {
                  id: rangesLabel

                  width: parent.width
                  text: "Pages"
                  help: "Page numbers or ranges, separated by commas, for example 1-3, 5, 8-10. Leave empty to print every page."
                  helpObjectName: "fileManagerPrintPagesHelp"
                  muted: !dialog._optionApplicable("pageRanges")
                }

                InputField {
                  id: rangesField

                  objectName: "fileManagerPrintPages"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: rangesLabel.bottom
                  anchors.topMargin: Ui.s
                  height: 36
                  fontSize: Ui.fontS
                  fieldColor: Ui.tint("foreground_0", 0.035)
                  placeholder: "All pages"
                  clearable: true
                  invalid: !dialog.rangeValid
                  enabled: dialog._optionApplicable("pageRanges")
                  opacity: enabled ? 1 : Ui.disabledOpacity
                  value: dialog.pageRangesDraft
                  onEdited: text => dialog._editingRanges(text)
                  onEscaped: dialog.close()

                  Component.onCompleted: input.selectByMouse = true
                }
              }

              DropdownField {
                id: mediaRow

                objectName: "fileManagerPrintMediaRow"
                width: form.width
                visible: dialog._choiceVisible("media")
                label: "Paper size"
                help: "The paper size loaded in the printer."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("media")
                available: dialog._optionApplicable("media")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("media", mediaRow)
              }

              DropdownField {
                id: orientationRow

                objectName: "fileManagerPrintOrientationRow"
                width: form.width
                visible: dialog._choiceVisible("orientation")
                label: "Orientation"
                help: "Whether pages print upright or rotated to landscape."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("orientation")
                available: dialog._optionApplicable("orientation")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("orientation", orientationRow)
              }

              DropdownField {
                id: colorRow

                objectName: "fileManagerPrintColorRow"
                width: form.width
                visible: dialog._choiceVisible("color")
                label: "Color"
                help: "Print in color or in black and white."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("color")
                available: dialog._optionApplicable("color")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("color", colorRow)
              }

              DropdownField {
                id: sidesRow

                objectName: "fileManagerPrintSidesRow"
                width: form.width
                visible: dialog._choiceVisible("sides")
                label: "Two-sided"
                help: "Print on one side of the sheet or on both."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("sides")
                available: dialog._optionApplicable("sides")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("sides", sidesRow)
              }

              DropdownField {
                id: mediaTypeRow

                objectName: "fileManagerPrintMediaTypeRow"
                width: parent.width
                visible: dialog._choiceVisible("mediaType")
                label: "Media type"
                help: "The kind of paper in the tray, such as plain, photo or glossy."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("mediaType")
                available: dialog._optionApplicable("mediaType")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("mediaType", mediaTypeRow)
              }

              DropdownField {
                id: qualityRow

                objectName: "fileManagerPrintQualityRow"
                width: parent.width
                visible: dialog._choiceVisible("quality")
                label: "Print quality"
                help: "Trade speed for detail. Draft is fastest and high quality is sharpest."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("quality")
                available: dialog._optionApplicable("quality")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("quality", qualityRow)
              }

              DropdownField {
                id: pagesPerSheetRow

                objectName: "fileManagerPrintPagesPerSheetRow"
                width: parent.width
                visible: dialog._choiceVisible("pagesPerSheet")
                label: "Pages per sheet"
                help: "Print several document pages on each side of a sheet."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("pagesPerSheet")
                available: dialog._optionApplicable("pagesPerSheet")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("pagesPerSheet", pagesPerSheetRow)
              }

              DropdownField {
                id: scalingRow

                objectName: "fileManagerPrintScalingRow"
                width: parent.width
                visible: dialog._choiceVisible("printScaling")
                label: "Scaling"
                help: "How the document is sized to fit the paper."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("printScaling")
                available: dialog._optionApplicable("printScaling")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("printScaling", scalingRow)
              }

              DropdownField {
                id: sourceRow

                objectName: "fileManagerPrintSourceRow"
                width: parent.width
                visible: dialog._choiceVisible("source")
                label: "Paper source"
                help: "Which tray the printer takes paper from."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("source")
                available: dialog._optionApplicable("source")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("source", sourceRow)
              }

              DropdownField {
                id: resolutionRow

                objectName: "fileManagerPrintResolutionRow"
                width: parent.width
                visible: dialog._choiceVisible("resolution")
                label: "Resolution"
                help: "How finely the printer reproduces detail, in dots per inch."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("resolution")
                available: dialog._optionApplicable("resolution")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("resolution", resolutionRow)
              }

              DropdownField {
                id: finishingRow

                objectName: "fileManagerPrintFinishingRow"
                width: parent.width
                visible: dialog._choiceVisible("finishings")
                label: "Finishing"
                help: "Stapling or other finishing applied to the printed sheets."
                helpObjectName: "fileManagerPrintFieldHelp"
                value: dialog._choiceLabel("finishings")
                available: dialog._optionApplicable("finishings")
                dropdown: chooserDrop
                onActivated: dialog._openChooser("finishings", finishingRow)
              }
            }

            // Representative placeholders for the capability-dependent rows:
            // the same heading, control height, spacing and rounding, so the
            // configuration layout is already on screen while the reply is in
            // flight. The pulse is the shared skeleton cadence; readiness, not
            // a timer, ends it.
            Column {
              id: configSkeleton

              objectName: "fileManagerPrintSkeleton"
              width: form.width
              spacing: Ui.l
              visible: dialog.configLoading
              opacity: dialog.configLoading ? 1 : 0

              Repeater {
                model: dialog.skeletonWidths

                delegate: Item {
                  id: skeletonRow

                  required property real modelData
                  required property int index

                  objectName: "fileManagerPrintSkeletonRow"
                  width: configSkeleton.width
                  height: skeletonLabel.height + Ui.s + skeletonControl.height

                  SkeletonBar {
                    id: skeletonLabel

                    width: 58
                    height: 12
                    pulse: dialog.configLoading
                    pulseIndex: skeletonRow.index
                  }

                  Rectangle {
                    id: skeletonControl

                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: skeletonLabel.bottom
                    anchors.topMargin: Ui.s
                    height: 36
                    radius: RoundingPolicy.radius
                    color: Ui.tint("foreground_0", 0.035)
                    border.width: 1
                    border.color: Ui.tint("foreground_1", 0.10)

                    SkeletonBar {
                      anchors.left: parent.left
                      anchors.leftMargin: Ui.m
                      anchors.verticalCenter: parent.verticalCenter
                      width: Math.round(parent.width * skeletonRow.modelData)
                      height: 8
                      tint: 0.2
                      pulse: dialog.configLoading
                      pulseIndex: skeletonRow.index
                    }
                  }
                }
              }
            }
          }
        }

        ScrollBar {
          id: printScrollBar

          anchors.top: printScroll.top
          anchors.bottom: printScroll.bottom
          anchors.right: parent.right
          flickable: printScroll
        }
      }
    }

    // --------------------------------------------------------------- footer
    Item {
      id: footer

      objectName: "fileManagerPrintFooter"
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 46

      Divider {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        color: Ui.tint("foreground_1", 0.10)
      }

      Text {
        objectName: "fileManagerPrintSummary"
        anchors.left: parent.left
        anchors.leftMargin: Ui.m
        anchors.right: footerButtons.left
        anchors.rightMargin: Ui.s
        anchors.verticalCenter: parent.verticalCenter
        text: dialog.submitError !== "" ? dialog.submitError : dialog._summary()
        color: dialog.submitError !== "" ? Ui.solid("red")
          : Ui.tint("foreground_1", 0.46)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        elide: Text.ElideRight
        textFormat: Text.PlainText
      }

      Row {
        id: footerButtons

        anchors.right: parent.right
        anchors.rightMargin: Ui.m
        anchors.verticalCenter: parent.verticalCenter
        spacing: Ui.s

        Button {
          objectName: "fileManagerPrintQueue"
          height: 26
          padH: Ui.m
          variant: "ghost"
          icon: Icons.url("list", "foreground_0")
          label: "Queue"
          enabled: dialog.printer !== ""
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          onClicked: dialog.openQueue()
        }

        Button {
          objectName: "fileManagerPrintCancel"
          height: 26
          padH: Ui.m
          variant: "outline"
          label: "Cancel"
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          onClicked: dialog.close()
        }

        Button {
          objectName: "fileManagerPrintSubmit"
          height: 26
          padH: Ui.m
          variant: "primary"
          icon: Icons.url("printer", "background_0")
          label: dialog.submitting ? "Sending…" : "Print"
          enabled: dialog.canSubmit
          animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
          onClicked: dialog._submit()
        }
      }
    }
  }

  // The shared choice list, anchored to whichever field opened it. It sits
  // above the card, and the card is disabled while it is open, so the list
  // owns the pointer and keyboard without spawning another window. The model,
  // the marked entry and the heading follow the option named on open, so a
  // capability or constraint update that lands while the list is up reaches
  // the rows without a rebuild; the list returns focus to its trigger on close.
  Dropdown {
    id: chooserDrop

    objectName: "fileManagerPrintChooser"
    anchors.fill: parent
    z: 11
    maxWidth: 640
    maxHeight: 360
    listObjectName: "fileManagerPrintChooserList"
    entries: dialog._chooserEntries()
    currentId: dialog._chooserCurrent()
    title: dialog.chooserTitle

    onActivated: entry => dialog._choose(String(entry.id))
  }

  // ---------------------------------------------------------- nested surfaces
  // The queue is the nested surface. It sits above the card and the card is
  // disabled while it is open, so the queue receives the pointer and keyboard
  // exclusively instead of competing with the dialog underneath.
  Item {
    id: overlayLayer

    anchors.fill: parent
    // Mapped through the close fade as well: a panel that lost its state on
    // the closing edge would vanish instead of animating away.
    visible: dialog.queueOpen || dialog.queueReveal > 0.001
    z: 10
    focus: dialog.queueOpen
    enabled: dialog.queueOpen

    Rectangle {
      id: queueScrim

      anchors.fill: parent
      color: "#99000000"
      opacity: dialog.queueReveal

      MouseArea {
        objectName: "fileManagerPrintQueueScrim"
        anchors.fill: parent
        // The scrim owns the pointer for the whole surface, including the
        // empty space around the panel: hover must not reach the form below.
        hoverEnabled: true
        acceptedButtons: Qt.AllButtons
        onClicked: dialog.closeOverlay()
        onWheel: wheel => { wheel.accepted = true }
      }
    }

    // ------------------------------------------------------------ print queue
    Rectangle {
      id: queuePanel

      objectName: "fileManagerPrintQueuePanel"
      visible: overlayLayer.visible
      anchors.centerIn: overlayLayer
      width: Math.min(440, card.width - 48)
      height: Math.min(440, card.height - 64)
      radius: RoundingPolicy.radius
      color: Ui.solid("background_0")
      border.width: 1
      border.color: Ui.tint("foreground_1", 0.2)
      // Same reveal contract as the card: the destination is published by
      // `queueOpen`, the presentation follows `queueReveal`, so an interrupted
      // open or close reverses from the frame it is on.
      opacity: dialog.queueReveal
      scale: 0.97 + 0.03 * dialog.queueReveal
      transform: Translate { y: 6 * (1 - dialog.queueReveal) }
      focus: dialog.queueOpen

      Keys.onPressed: event => {
        if (event.key === Qt.Key_Escape) {
          event.accepted = true
          dialog.closeOverlay()
        }
      }

      Item {
        id: queueHeader

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: 54

        Text {
          id: queueTitle

          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.right: queueClose.left
          anchors.rightMargin: Ui.s
          anchors.top: parent.top
          anchors.topMargin: Ui.m
          text: "Print queue"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: true
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }

        Text {
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.right: queueClose.left
          anchors.rightMargin: Ui.s
          anchors.top: queueTitle.bottom
          anchors.topMargin: 2
          text: dialog._printerDisplay(dialog.printer)
          color: Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }

        IconButton {
          id: refreshButton

          objectName: "fileManagerPrintJobsRefresh"
          anchors.right: queueClose.left
          anchors.rightMargin: 2
          anchors.verticalCenter: parent.verticalCenter
          name: "rotate-cw"
          slotSize: 26
          iconSize: 12
          flat: true
          tipText: "Refresh print queue"
          enabled: dialog.printer !== "" && !dialog.loadingJobs
          onClicked: dialog._requestJobs()
        }

        IconButton {
          id: queueClose

          objectName: "fileManagerPrintQueueClose"
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          name: "xmark"
          slotSize: 26
          iconSize: 12
          flat: true
          tipText: "Close"
          onClicked: dialog.closeOverlay()
        }
      }

      Text {
        id: queueStatus

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: queueHeader.bottom
        anchors.leftMargin: Ui.m
        anchors.rightMargin: Ui.m
        text: {
          if (dialog.jobsError !== "") return dialog.jobsError
          if (dialog.loadingJobs && jobModel.count === 0) return "Reading the queue…"
          if (jobModel.count === 0) return "No print jobs"
          return ""
        }
        color: dialog.jobsError !== "" ? Ui.solid("red")
          : Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        wrapMode: Text.Wrap
        textFormat: Text.PlainText
      }

      ListView {
        id: queueList

        objectName: "fileManagerPrintQueueList"
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: queueStatus.bottom
        anchors.bottom: parent.bottom
        anchors.topMargin: Ui.s
        anchors.leftMargin: Ui.s
        anchors.rightMargin: Ui.s
        anchors.bottomMargin: Ui.s
        clip: true
        model: jobModel
        boundsBehavior: Flickable.StopAtBounds
        spacing: 2
        focus: dialog.queueOpen

        Keys.onPressed: event => {
          if (event.key === Qt.Key_Escape) {
            event.accepted = true
            dialog.closeOverlay()
          }
        }

        delegate: Item {
          id: queueRow

          required property var modelData

          width: queueList.width
          height: 44

          Column {
            anchors.left: parent.left
            anchors.leftMargin: Ui.s
            anchors.right: cancelButton.left
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            spacing: 1

            Text {
              width: parent.width
              text: String(queueRow.modelData.title ?? "")
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              text: String(queueRow.modelData.detail ?? "")
              color: queueRow.modelData.failed === true ? Ui.solid("red")
                : Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
          }

          Button {
            id: cancelButton

            objectName: "fileManagerPrintJobCancel"
            anchors.right: parent.right
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            height: 24
            padH: Ui.s
            variant: "ghost"
            label: "Cancel"
            danger: true
            visible: queueRow.modelData.active === true
            enabled: dialog.cancellingJob === 0
            animationsEnabled: MotionPolicy.enabled && dialog.reveal >= 0.999
            onClicked: dialog._cancelJob(queueRow.modelData.jobId)
          }
        }
      }

      ScrollBar {
        anchors.top: queueList.top
        anchors.bottom: queueList.bottom
        anchors.right: parent.right
        flickable: queueList
      }
    }
  }
}
