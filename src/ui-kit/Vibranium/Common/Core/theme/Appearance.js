.pragma library

// The light/dark/system appearance vocabulary for surfaces that carry their
// own document palette (Canvas and Paint). The shell palette is authoritative
// for chrome; this module only answers which palette a surface should read,
// so the two apps cannot disagree about what "system" means.

var MODES = ["light", "dark", "system"]

// A stored mode is always one of MODES. Unknown and missing values follow the
// system, which is the shipped default.
function normalize(mode) {
  const next = String(mode === undefined || mode === null ? "" : mode).toLowerCase()
  return MODES.indexOf(next) !== -1 ? next : "system"
}

function _hex(color) {
  const s = String(color === undefined || color === null ? "" : color).trim()
  if (s.charAt(0) !== "#") return null
  const h = s.substring(1)
  if (!/^[0-9a-fA-F]+$/.test(h)) return null
  if (h.length === 3 || h.length === 4) {
    return {
      r: parseInt(h.charAt(0) + h.charAt(0), 16) / 255,
      g: parseInt(h.charAt(1) + h.charAt(1), 16) / 255,
      b: parseInt(h.charAt(2) + h.charAt(2), 16) / 255
    }
  }
  if (h.length === 6 || h.length === 8) {
    return {
      r: parseInt(h.substring(0, 2), 16) / 255,
      g: parseInt(h.substring(2, 4), 16) / 255,
      b: parseInt(h.substring(4, 6), 16) / 255
    }
  }
  return null
}

function _rgb(color) {
  const s = String(color === undefined || color === null ? "" : color).trim()
  const m = s.match(/^rgba?\s*\(([^)]*)\)$/i)
  if (m === null) return null
  const parts = m[1].split(/[\s,]+/).filter(part => part !== "")
  if (parts.length < 3) return null
  const out = []
  for (let i = 0; i < 3; i++) {
    const raw = parts[i]
    const pct = raw.charAt(raw.length - 1) === "%"
    const n = parseFloat(pct ? raw.substring(0, raw.length - 1) : raw)
    if (!isFinite(n)) return null
    out.push(pct ? n / 100 : n / 255)
  }
  return { r: out[0], g: out[1], b: out[2] }
}

// Perceived luminance in [0, 1], or -1 when the value is not a color. The
// coefficients are the same ones the Canvas system check has always used.
function luminance(color) {
  const c = _hex(color) ?? _rgb(color)
  if (c === null) return -1
  const r = Math.max(0, Math.min(1, c.r))
  const g = Math.max(0, Math.min(1, c.g))
  const b = Math.max(0, Math.min(1, c.b))
  return 0.2126 * r + 0.7152 * g + 0.0722 * b
}

// Whether a system background reads as dark. An unreadable color is light:
// a surface that cannot tell must not flip to dark ink.
function systemDark(background) {
  const l = luminance(background)
  return l >= 0 && l < 0.5
}

// The resolved appearance. A fixed mode wins; "system" follows the palette
// background the surface actually paints its chrome on.
function isDark(mode, background) {
  const m = normalize(mode)
  if (m === "dark") return true
  if (m === "light") return false
  return systemDark(background)
}

// The mode one step along the light -> dark -> system cycle.
function next(mode) {
  const m = normalize(mode)
  if (m === "light") return "dark"
  if (m === "dark") return "system"
  return "light"
}
