.pragma library

.import Vibranium.Common.Io as Io
.import "./FileManagerListing.js" as Listing

// Operation notice copy and progress text. The result formatter owns the
// copy, move, trash and archive wording; selection, history and reload work
// stay in the caller's completion callback. The QML window owns the live task
// state and passes only the accent color the rendered notice uses.

function titleRich(task) {
  return task?.running === true && task?.kind === "archiveCompress"
    && String(task?.archiveName ?? "") !== ""
}

// Only the running compression title carries markup; a settled card falls
// back to its plain result label, which must never be parsed as HTML.
function title(task, accent) {
  if (task?.cancelling) return task.slot === "archive" ? "Cancelling…" : "Cancelling..."
  if (titleRich(task)) return "Compressing <font color=\""
    + String(accent ?? "") + "\">" + Listing.escapeHtml(String(task.archiveName))
    + "</font>"
  if (task?.phase === "preparing") return "Preparing…"
  return task?.label ?? ""
}

function fraction(task) {
  const total = Number(task?.progress?.total) || 0
  if (total <= 0) return -1
  if (!task.running && !task.cancelled && (!task.failed || task.keepSummary)) return 1
  return Math.max(0, Math.min(1, (Number(task.progress.done) || 0) / total))
}

function stats(task) {
  const progress = task?.progress
  const showCounts = task?.running || (task?.cancelled && task.slot === "files")
  if (!showCounts || !progress || task.hideCounts) return ""
  const parts = []
  if (task.running && progress.bytesPerSecond > 0)
    parts.push(Io.FilePickerModel.formatSize(progress.bytesPerSecond) + "/s")
  for (const [done, total, name] of [
    [progress.filesDone, progress.filesTotal, "file"],
    [progress.foldersDone, progress.foldersTotal, "folder"]
  ]) {
    if (total > 0) parts.push(done + "/" + total + " " + name + "s")
    else if (task.unknownCounts) parts.push(done + " " + name + (done === 1 ? "" : "s"))
  }
  if (parts.length === 0 && progress.total > 0 && task.slot === "files")
    parts.push(progress.done + "/" + progress.total + " items")
  return parts.join(" • ")
}

function summary(task) {
  if (!task || (task.failed && !task.keepSummary)) return ""
  const text = task.summaryText ?? summaryLine(task, "")
  if (!task.hideCounts) return text
  return text.split(" • ").filter(part => !/^\d[\d,]*\s+(?:files?|folders?)$/.test(part.trim())).join(" • ")
}

function summaryLine(result, fallbackLabel) {
  const summary = result?.summary && typeof result.summary === "object" ? result.summary : {}
  const files = Number(summary.files)
  const folders = Number(summary.folders)
  const bytes = Number(summary.bytes)
  const duration = Number(summary.durationMs)
  const rate = Number(summary.averageBytesPerSecond)
  const parts = []
  // A failed root operation has no successful counts. Printing "0 files •
  // 0 folders" on the error only adds noise; counts appear once at least
  // one file or folder was actually handled.
  if (Number.isFinite(files) && files > 0) parts.push(files + (files === 1 ? " file" : " files"))
  if (Number.isFinite(folders) && folders > 0) parts.push(folders + (folders === 1 ? " folder" : " folders"))
  if (Number.isFinite(bytes) && bytes > 0) parts.push(Io.FilePickerModel.formatSize(bytes))
  if (Number.isFinite(duration) && duration > 0) parts.push((duration / 1000).toFixed(1) + " s")
  if (Number.isFinite(rate) && rate > 0) parts.push(Io.FilePickerModel.formatSize(rate) + "/s avg")
  return parts.length > 0 ? parts.join(" • ") : String(fallbackLabel ?? "")
}

// Counts are the one part of an operation notice that changes value. Keep
// the plain strings above for tests and copy, and build the displayed form
// here so the amount, never the whole sentence, carries the accent.
function accentCounts(text, accent) {
  const raw = String(text ?? "")
  if (raw === "") return ""
  const clean = String(accent ?? "").replace(/"/g, "")
  return raw.replace(/(\d[\d,]*(?:\/\d[\d,]*)?)(\s+(?:files?|folders?)\b)/g,
    '<font color="' + clean + '">$1</font>$2')
}
