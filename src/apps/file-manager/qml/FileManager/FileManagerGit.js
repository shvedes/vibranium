.pragma library

// The per-entry git status bits mirror src/gitservice.h GitSignBit. The
// details column, the compact rows and the icon tiles all read the same
// ordered segment list, so the colors and labels stay in lockstep.
const CONFLICT = 1
const DELETED = 2
const MODIFIED = 4
const RENAMED = 8
const ADDED = 16
const UNTRACKED = 32

const ENTRIES = [
  { bit: CONFLICT, key: "conflict", label: "Conflict", colorKey: "purple", glyph: "!" },
  { bit: DELETED, key: "deleted", label: "Deleted", colorKey: "red", glyph: "-" },
  { bit: MODIFIED, key: "modified", label: "Modified", colorKey: "yellow", glyph: "~" },
  { bit: RENAMED, key: "renamed", label: "Renamed", colorKey: "blue", glyph: "→" },
  { bit: ADDED, key: "added", label: "Added", colorKey: "green", glyph: "+" },
  { bit: UNTRACKED, key: "untracked", label: "Untracked", colorKey: "foreground_1", glyph: "+" }
]

function colorAlpha(colorKey) {
  return colorKey === "foreground_1" ? 0.65 : 1
}

function bits(value) {
  const number = Number(value)
  return Number.isFinite(number) && number > 0 ? Math.floor(number) : 0
}

function segments(value) {
  const mask = bits(value)
  const out = []
  if (mask === 0) return out
  for (let i = 0; i < ENTRIES.length; i++) {
    const entry = ENTRIES[i]
    if ((mask & entry.bit) === 0) continue
    out.push({ key: entry.key, label: entry.label, colorKey: entry.colorKey })
  }
  return out
}

function colors(value) {
  const entries = segments(value)
  const out = []
  for (let i = 0; i < entries.length; i++) out.push(entries[i].colorKey)
  return out
}

function primary(value) {
  const entries = segments(value)
  return entries.length > 0 ? entries[0] : null
}

function primaryColorKey(value) {
  const entry = primary(value)
  return entry === null ? "foreground_1" : entry.colorKey
}

function parseCounts(value) {
  const text = String(value ?? "").trim()
  if (text === "") return null
  const parts = text.split(",")
  if (parts.length !== ENTRIES.length) return null
  const out = []
  for (let i = 0; i < parts.length; i++) {
    const count = Number(parts[i])
    if (!Number.isFinite(count) || count < 0) return null
    out.push(Math.floor(count))
  }
  return out
}

function tokenList(maskValue, countsText, staged) {
  const mask = bits(maskValue)
  if (mask === 0) return []
  const counts = parseCounts(countsText)
  const out = []
  for (let i = 0; i < ENTRIES.length; i++) {
    const entry = ENTRIES[i]
    if ((mask & entry.bit) === 0) continue
    let count = counts ? counts[i] : 0
    if (!(count > 0)) count = 1
    out.push({
      key: entry.key,
      label: entry.label,
      colorKey: entry.colorKey,
      count: count,
      staged: staged === true,
      text: entry.glyph + count
    })
  }
  return out
}

// Conventional git-status counters: -N deleted, ~N modified, +N added or
// untracked, with a count of changed entries in that category. Folders
// aggregate their descendants; a single file counts as one.
function tokens(value, countsText) {
  return tokenList(value, countsText, false)
}

// Staged tokens come first, then unstaged tokens. The Details column gives
// staged tokens a tinted pill and leaves unstaged tokens plain.
function sideTokens(stagedValue, unstagedValue, stagedCountsText,
                   unstagedCountsText, fallbackValue, fallbackCountsText) {
  const stagedMask = bits(stagedValue)
  const unstagedMask = bits(unstagedValue)
  if (stagedMask === 0 && unstagedMask === 0)
    return tokens(fallbackValue, fallbackCountsText)
  return tokenList(stagedMask, stagedCountsText, true)
    .concat(tokenList(unstagedMask, unstagedCountsText, false))
}

function sideSummary(stagedValue, unstagedValue, stagedCountsText,
                     unstagedCountsText, fallbackValue, fallbackCountsText) {
  const entries = sideTokens(stagedValue, unstagedValue, stagedCountsText,
    unstagedCountsText, fallbackValue, fallbackCountsText)
  const text = []
  for (let i = 0; i < entries.length; i++) text.push(entries[i].text)
  return text.join(" ")
}

function sideTooltip(stagedValue, unstagedValue, stagedCountsText,
                     unstagedCountsText, fallbackValue, fallbackCountsText) {
  const stagedMask = bits(stagedValue)
  const unstagedMask = bits(unstagedValue)
  if (stagedMask === 0 && unstagedMask === 0)
    return tooltip(fallbackValue, fallbackCountsText)
  const entries = sideTokens(stagedValue, unstagedValue, stagedCountsText,
    unstagedCountsText, fallbackValue, fallbackCountsText)
  const labels = []
  for (let i = 0; i < entries.length; i++) {
    labels.push(entries[i].count + " " + entries[i].label
      + (entries[i].staged ? " (staged)" : " (unstaged)"))
  }
  return labels.join(" · ")
}

// Indicator segments. Staged-only categories use a quieter alpha; a
// category present on both sides contributes a dim staged segment followed
// by a solid unstaged segment. Older data without side masks falls back to
// one solid segment per combined category.
function sideColors(statusValue, stagedValue, unstagedValue) {
  const mask = bits(statusValue)
  const staged = bits(stagedValue)
  const unstaged = bits(unstagedValue)
  const out = []
  if (staged === 0 && unstaged === 0) {
    for (let i = 0; i < ENTRIES.length; i++) {
      const entry = ENTRIES[i]
      if ((mask & entry.bit) === 0) continue
      out.push({ colorKey: entry.colorKey, alpha: 1 })
    }
    return out
  }
  for (let i = 0; i < ENTRIES.length; i++) {
    const entry = ENTRIES[i]
    const hasStaged = (staged & entry.bit) !== 0
    const hasUnstaged = (unstaged & entry.bit) !== 0
    if (hasStaged)
      out.push({ colorKey: entry.colorKey, alpha: 0.45 })
    if (hasUnstaged)
      out.push({ colorKey: entry.colorKey, alpha: 1 })
    if (!hasStaged && !hasUnstaged && (mask & entry.bit) !== 0)
      out.push({ colorKey: entry.colorKey, alpha: 1 })
  }
  return out
}

function summary(value, countsText) {
  const entries = tokens(value, countsText)
  const text = []
  for (let i = 0; i < entries.length; i++) text.push(entries[i].text)
  return text.join(" ")
}

function tooltip(value, countsText) {
  const entries = tokens(value, countsText)
  const labels = []
  for (let i = 0; i < entries.length; i++)
    labels.push(entries[i].count + " " + entries[i].label)
  return labels.join(" · ")
}
