// Photo adjustment math: the live preview's parameter range and the color
// matrix the export applies. The viewer's MultiEffect sliders and its saved
// file both read this library, so the grade on screen and the grade written
// to disk are the same operation expressed twice.
//
// Brightness, contrast and saturation are all affine per-channel operations,
// so their composition is one 3x3 matrix plus one offset:
//
//   out = kC * (kS * v + (1 - kS) * luma(v)) + (b - 0.5 * c)
//       = (kC * M_sat) * v + (b - 0.5 * c)
//
// where kC = 1 + contrast, kS = 1 + saturation and luma matches MultiEffect. The
// matrix is applied first and the offset second, which is the order
// ImageMagick's -color-matrix and -evaluate take.
.pragma library

var KEYS = ["brightness", "contrast", "saturation"]

var SLIDERS = [
  { key: "brightness", label: "Brightness", min: -1, max: 1, step: 0.01 },
  { key: "contrast", label: "Contrast", min: -1, max: 1, step: 0.01 },
  { key: "saturation", label: "Saturation", min: -1, max: 1, step: 0.01 }
]

// Qt Quick MultiEffect shader saturation weights.
var LUMA = [0.299, 0.587, 0.114]

function _finite(value) {
  return typeof value === "number" && Number.isFinite(value)
}

function _clamp(value, lo, hi) {
  return Math.max(lo, Math.min(hi, value))
}

function defaults() {
  return { brightness: 0, contrast: 0, saturation: 0 }
}

// One slider's legal value. A non-finite or missing value is the neutral
// answer, not a thrown error: a binding can read before the panel exists.
function clamp(key, value) {
  const n = Number(value)
  if (!_finite(n)) return 0
  return _clamp(n, -1, 1)
}

// A fresh record with every key present and in range, so callers can hand a
// partial or stale object to the matrix without repeating the guards.
function normalize(adjust) {
  const a = adjust !== null && adjust !== undefined ? adjust : ({})
  return {
    brightness: clamp("brightness", a.brightness),
    contrast: clamp("contrast", a.contrast),
    saturation: clamp("saturation", a.saturation)
  }
}

function isDefault(adjust) {
  const a = normalize(adjust)
  return a.brightness === 0 && a.contrast === 0 && a.saturation === 0
}

function active(adjust) {
  return !isDefault(adjust)
}

// The composed 3x3 matrix, row-major.
function matrix(adjust) {
  const a = normalize(adjust)
  const kC = 1 + a.contrast
  const kS = 1 + a.saturation
  return [
    kC * (kS + (1 - kS) * LUMA[0]), kC * (1 - kS) * LUMA[1], kC * (1 - kS) * LUMA[2],
    kC * (1 - kS) * LUMA[0], kC * (kS + (1 - kS) * LUMA[1]), kC * (1 - kS) * LUMA[2],
    kC * (1 - kS) * LUMA[0], kC * (1 - kS) * LUMA[1], kC * (kS + (1 - kS) * LUMA[2])
  ]
}

// The additive offset in 0..1 channel units. Contrast pivots on 0.5, so its
// own offset is already folded in here.
function offset(adjust) {
  const a = normalize(adjust)
  return a.brightness - 0.5 * a.contrast
}

function _num(value) {
  // Six decimals is far below one 8-bit step and keeps the argv free of
  // exponent notation.
  return String(Math.round(value * 1e6) / 1e6)
}

// "-color-matrix" plus its nine values, as one argv fragment. Empty when
// every slider is neutral: a grader that changes nothing should not touch
// the file's pixels.
function matrixArgs(adjust) {
  if (!active(adjust)) return []
  const m = matrix(adjust)
  const values = []
  for (let i = 0; i < m.length; i++) values.push(_num(m[i]))
  return ["-color-matrix", values.join(" ")]
}

// The full modifier list for magick, including the offset evaluation. The
// channel scoping keeps the offset off alpha; without it a transparent
// export would gain a half-opaque background.
function magickArgs(adjust) {
  const args = matrixArgs(adjust)
  if (args.length === 0) return []
  const off = offset(adjust)
  const pct = _num(off * 100) + "%"
  return ["-channel", "RGB"].concat(args)
    .concat(["-evaluate", "add", pct, "+channel"])
}

// The slider's own readout: a signed percentage, "0%" at rest.
function valueText(adjust, key) {
  if (key === undefined || !KEYS.includes(key)) return ""
  const pct = Math.round(normalize(adjust)[key] * 100)
  return (pct > 0 ? "+" : "") + pct + "%"
}
