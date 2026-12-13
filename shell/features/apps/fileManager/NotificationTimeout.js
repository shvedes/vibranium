.pragma library

// Reading time is measured from the text the user can actually read. The
// bounds keep a one-word confirmation from disappearing before it is noticed
// and stop a long summary from holding the corner indefinitely.
var MIN_MS = 2600
var MAX_MS = 16000
var BASE_MS = 2600
var PER_WORD_MS = 160
var PER_CHAR_MS = 8
var PER_LINE_MS = 280
var PER_EXTRA_DETAIL_MS = 320
var INTERACTIVE_MS = 900

function plainText(value) {
  let text = String(value ?? "")
  text = text.replace(/<br\s*\/?>/gi, "\n")
  let previous
  do {
    previous = text
    text = text.replace(/<[^>]*>/g, "")
  } while (text !== previous)
  text = text.replace(/&nbsp;/gi, " ")
  text = text.replace(/&amp;/gi, "&")
  text = text.replace(/&lt;/gi, "<")
  text = text.replace(/&gt;/gi, ">")
  text = text.replace(/&quot;/gi, "\"")
  text = text.replace(/&#39;/gi, "'")
  return text.replace(/[ \t]+/g, " ").trim()
}

function importanceScale(importance) {
  switch (String(importance ?? "")) {
  case "warning": return 1.2
  case "error": return 1.35
  case "cancelled": return 1.1
  default: return 1
  }
}

function readingMs(content) {
  const title = plainText(content?.title)
  const lines = Array.isArray(content?.lines)
    ? content.lines.map(plainText).filter(line => line !== "")
    : []
  const text = [title].concat(lines).join("\n").trim()
  if (text === "") return MIN_MS

  const words = text.split(/\s+/).length
  const chars = text.length
  const newlines = (text.match(/\n/g) || []).length
  let ms = BASE_MS
  ms += Math.max(words * PER_WORD_MS, chars * PER_CHAR_MS)
  ms += newlines * PER_LINE_MS
  ms += Math.max(0, lines.length - 1) * PER_EXTRA_DETAIL_MS
  ms = Math.round(ms * importanceScale(content?.importance))
  if (content?.interactive === true) ms += INTERACTIVE_MS
  return Math.min(MAX_MS, Math.max(MIN_MS, ms))
}
