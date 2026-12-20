.pragma library

// tldraw's palette, so a drawing looks the same in either theme. The app's
// chrome comes from the shell theme; these values are document colors and
// travel with the canvas, exactly as godraw's editor/theme.go did.

// Ordered by hue, then the neutrals: the picker reads as a spectrum instead
// of an arbitrary list. "white" stays defined below for old documents, but is
// not offered here: in the dark palette its swatch sat next to black (which is
// deliberately light ink there) and the two were indistinguishable.
var colors = [
  "red", "light-red", "orange", "yellow",
  "light-green", "green", "light-blue", "blue",
  "violet", "light-violet", "pink", "grey",
  "black"
]

function sw(solid, semi, pattern, fill, lined, noteFill, noteText, frameStroke, frameFill, frameText, highlight) {
  return {
    solid: solid, semi: semi, pattern: pattern, fill: fill, lined: lined,
    noteFill: noteFill, noteText: noteText,
    frameStroke: frameStroke, frameFill: frameFill, frameText: frameText,
    highlight: highlight
  }
}

var light = {
  dark: false,
  text: "#000000",
  background: "#f9fafb",
  solid: "#fcfffe",
  selection: "#2f80ed",
  selectionFill: "#2f80ed3d",
  brushFill: "#8f8f8f1a",
  brushLine: "#8f8f8f40",
  laser: "#ff0000",
  grid: "#bcc1c7",
  panel: "#ffffff",
  swatches: {
    "black": sw("#1d1d1d", "#e8e8e8", "#494949", "#1d1d1d", "#363636", "#FCE19C", "#000000", "#717171", "#ffffff", "#000000", "#fddd00"),
    "blue": sw("#4465e9", "#dce1f8", "#6681ee", "#4465e9", "#6580ec", "#8AA3FF", "#000000", "#6681ec", "#f9fafe", "#000000", "#10acff"),
    "green": sw("#099268", "#d3e9e3", "#39a785", "#099268", "#0bad7c", "#6FC896", "#000000", "#37a684", "#f8fcfa", "#000000", "#00ffc8"),
    "grey": sw("#9fa8b2", "#eceef0", "#bcc3c9", "#9fa8b2", "#bbc1c9", "#C0CAD3", "#000000", "#aaaaab", "#fcfcfd", "#000000", "#cbe7f1"),
    "light-blue": sw("#4ba1f1", "#ddedfa", "#6fbbf8", "#4ba1f1", "#7abaf5", "#9BC4FD", "#000000", "#6cb2f3", "#fafcff", "#000000", "#00f4ff"),
    "light-green": sw("#4cb05e", "#dbf0e0", "#65cb78", "#4cb05e", "#7ec88c", "#98D08A", "#000000", "#6dbe7c", "#fafdfa", "#000000", "#65f641"),
    "light-red": sw("#f87777", "#f4dadb", "#fe9e9e", "#f87777", "#f99a9a", "#F7A5A1", "#000000", "#f89090", "#fffbfb", "#000000", "#ff7fa3"),
    "light-violet": sw("#e085f4", "#f5eafa", "#e9acf8", "#e085f4", "#e9abf7", "#DFB0F9", "#000000", "#e59bf5", "#fefbff", "#000000", "#ff88ff"),
    "orange": sw("#e16919", "#f8e2d4", "#f78438", "#e16919", "#ea8643", "#FAA475", "#000000", "#e68544", "#fef9f6", "#000000", "#ffa500"),
    "pink": sw("#e64980", "#f7dbe5", "#ee6f9d", "#e64980", "#e96b97", "#F7A5C2", "#000000", "#e97aa0", "#fffafc", "#000000", "#ff5c9e"),
    "red": sw("#e03131", "#f4dadb", "#e55959", "#e03131", "#e75f5f", "#FC8282", "#000000", "#e55757", "#fef9f9", "#000000", "#ff636e"),
    "violet": sw("#ae3ec9", "#ecdcf2", "#bd63d3", "#ae3ec9", "#be68d4", "#DB91FD", "#000000", "#bc62d3", "#fdf9fd", "#000000", "#c77cff"),
    "yellow": sw("#f1ac4b", "#f9f0e6", "#fecb92", "#f1ac4b", "#f5c27a", "#FED49A", "#000000", "#f3bb6c", "#fffdfa", "#000000", "#fddd00"),
    "white": sw("#FFFFFF", "#f5f5f5", "#f9f9f9", "#FFFFFF", "#ffffff", "#FFFFFF", "#000000", "#7d7d7d", "#ffffff", "#000000", "#ffffff")
  }
}

var dark = {
  dark: true,
  text: "#f9fafb",
  background: "#101012",
  solid: "#010403",
  selection: "#2f80ed",
  selectionFill: "#2491ff33",
  brushFill: "#8f8f8f1a",
  brushLine: "#8f8f8f40",
  laser: "#ff0000",
  grid: "#3a3a3f",
  panel: "#17171a",
  swatches: {
    "black": sw("#f2f2f2", "#2c3036", "#989898", "#f2f2f2", "#ffffff", "#2c2c2c", "#f2f2f2", "#5c5c5c", "#0c0c0c", "#f2f2f2", "#d2b700"),
    "blue": sw("#4f72fc", "#262d40", "#3a4b9e", "#4f72fc", "#3c5cdd", "#2A3F98", "#f2f2f2", "#384994", "#11141f", "#f2f2f2", "#0079d2"),
    "green": sw("#099268", "#253231", "#366a53", "#099268", "#087856", "#014429", "#f2f2f2", "#10513C", "#0E1614", "#f2f2f2", "#009774"),
    "grey": sw("#9398b0", "#33373c", "#7c8187", "#9398b0", "#8388a5", "#56595F", "#f2f2f2", "#42474D", "#151719", "#f2f2f2", "#9cb4cb"),
    "light-blue": sw("#4dabf7", "#2a3642", "#4d7aa9", "#4dabf7", "#2793ec", "#1F5495", "#f2f2f2", "#075797", "#0B1823", "#f2f2f2", "#00bdc8"),
    "light-green": sw("#40c057", "#2a3830", "#4e874e", "#40c057", "#37a44b", "#21581D", "#f2f2f2", "#1C5427", "#0F1911", "#f2f2f2", "#00a000"),
    "light-red": sw("#ff8787", "#3c2b2b", "#a56767", "#ff8787", "#ff6666", "#7a3333", "#f2f2f2", "#6f3232", "#181212", "#f2f2f2", "#db005b"),
    "light-violet": sw("#e599f7", "#383442", "#9770a9", "#e599f7", "#dc71f4", "#762F8E", "#f2f2f2", "#6c367a", "#1C151E", "#f2f2f2", "#c400c7"),
    "orange": sw("#f76707", "#3b2e27", "#9f552d", "#f76707", "#f54900", "#7c3905", "#f2f2f2", "#773a0e", "#1c1512", "#f2f2f2", "#d07a00"),
    "pink": sw("#f06595", "#3a2730", "#a94d6d", "#f06595", "#d95c87", "#7A2F48", "#f2f2f2", "#8a3850", "#1a0f14", "#f2f2f2", "#ff6ba6"),
    "red": sw("#e03131", "#382726", "#8f3734", "#e03131", "#c31d1d", "#7e201f", "#f2f2f2", "#701e1e", "#1b1313", "#f2f2f2", "#de002c"),
    "violet": sw("#ae3ec9", "#342938", "#763a8b", "#ae3ec9", "#8f2fa7", "#5f1c70", "#f2f2f2", "#6d1583", "#1b0f21", "#f2f2f2", "#9e00ee"),
    "yellow": sw("#ffc034", "#3b352b", "#fecb92", "#ffc034", "#ffae00", "#8a5e1c", "#f2f2f2", "#684e12", "#1e1911", "#f2f2f2", "#d2b700"),
    "white": sw("#f3f3f3", "#f5f5f5", "#f9f9f9", "#f3f3f3", "#f3f3f3", "#eaeaea", "#1d1d1d", "#ffffff", "#ffffff", "#000000", "#ffffff")
  }
}

function palette(isDark) { return isDark ? dark : light }

function isHex(value) {
  return /^#[0-9a-f]{6}$/i.test(String(value === undefined || value === null ? "" : value))
}

function _channels(hex) {
  const h = String(hex).replace("#", "")
  return {
    r: parseInt(h.substring(0, 2), 16),
    g: parseInt(h.substring(2, 4), 16),
    b: parseInt(h.substring(4, 6), 16)
  }
}

function _rgba(hex, alpha) {
  const c = _channels(hex)
  return "rgba(" + c.r + ", " + c.g + ", " + c.b + ", " + alpha + ")"
}

// A custom document color keeps the same swatch shape as the named palette,
// so every renderer and the note/frame chrome can stay on one lookup path.
function customSwatch(hex) {
  const color = String(hex).toLowerCase()
  const c = _channels(color)
  const luma = (0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b) / 255
  const ink = luma > 0.55 ? "#111111" : "#ffffff"
  return sw(color, _rgba(color, 0.22), _rgba(color, 0.5), color, color,
    color, ink, color, _rgba(color, 0.06), ink, _rgba(color, 0.45))
}

function swatch(pal, name) {
  const named = pal.swatches[name]
  if (named !== undefined) return named
  if (isHex(name)) return customSwatch(name)
  return pal.swatches.black
}

function strokeWidth(size) {
  if (size === "s") return 2
  if (size === "l") return 7
  if (size === "xl") return 13
  return 4
}

function fontSize(size) {
  if (size === "s") return 14
  if (size === "l") return 34
  if (size === "xl") return 52
  return 22
}

function labelSize(size) {
  if (size === "s") return 14
  if (size === "l") return 30
  if (size === "xl") return 44
  return 22
}

function arrowLabelSize(size) {
  if (size === "s") return 14
  if (size === "l") return 28
  if (size === "xl") return 38
  return 20
}

// The handwriting font ships beside the app; the other three are the
// platform's own stacks, matching the four tldraw fonts.
function fontFamily(font, drawFamily) {
  if (font === "draw") return drawFamily || "sans-serif"
  if (font === "serif") return "serif"
  if (font === "mono") return "monospace"
  return "sans-serif"
}

// Dash lengths are document pixels, before the round cap adds its half-stroke
// to each end. A 1.6-width dash therefore reads as a 2.6-width bar, and the
// 2.5-width gap leaves 1.5 widths of visible space between bars or dots. Tying
// both to the stroke keeps a dotted line a dot chain at every size instead of
// a handful of specks separated by an ever-growing gulf.
function dashGap(width) {
  return width * 2.5
}

function dashArray(dash, width) {
  if (dash === "dashed") return [width * 1.6, dashGap(width)]
  if (dash === "dotted") return [0.001, dashGap(width)]
  return []
}

function arrowheadSize(size) {
  if (size === "s") return 8
  if (size === "l") return 24
  if (size === "xl") return 36
  return 15
}

function noteSize() { return 200 }

var fonts = [
  { id: "draw", label: "Draw" },
  { id: "sans", label: "Sans" },
  { id: "serif", label: "Serif" },
  { id: "mono", label: "Mono" }
]

var sizes = [
  { id: "s", label: "S" },
  { id: "m", label: "M" },
  { id: "l", label: "L" },
  { id: "xl", label: "XL" }
]

var fills = [
  { id: "none", label: "None" },
  { id: "semi", label: "Semi" },
  { id: "solid", label: "Solid" },
  { id: "pattern", label: "Pattern" }
]

// "draw" remains a legacy id that renders solid, but it is no longer offered:
// it was indistinguishable from Solid and only made the picker ambiguous.
var dashes = [
  { id: "solid", label: "Solid" },
  { id: "dashed", label: "Dashed" },
  { id: "dotted", label: "Dotted" }
]

var arrowheads = [
  { id: "none", label: "None" },
  { id: "arrow", label: "Arrow" },
  { id: "triangle", label: "Triangle" },
  { id: "square", label: "Square" },
  { id: "dot", label: "Dot" },
  { id: "pipe", label: "Pipe" },
  { id: "diamond", label: "Diamond" },
  { id: "inverted", label: "Inverted" }
]

// The picker groups these in the order below: primitives first, then the
// regular polygons, directional glyphs, marks and decorative shapes. `geos`
// is the flat form used by the model and persistence; `geoSections` is the
// display grouping the palette renders.
var geoSections = [
  { label: "Basic", geos: ["rectangle", "ellipse", "oval"] },
  { label: "Polygons", geos: ["triangle", "diamond", "rhombus", "trapezoid", "pentagon", "hexagon", "octagon", "star"] },
  { label: "Arrows", geos: ["arrow-left", "arrow-up", "arrow-right", "arrow-down"] },
  { label: "Marks", geos: ["x-box", "check-box", "cross"] },
  { label: "Decorative", geos: ["cloud", "heart"] }
]

var geos = []
for (var gi = 0; gi < geoSections.length; gi++) {
  for (var gj = 0; gj < geoSections[gi].geos.length; gj++) geos.push(geoSections[gi].geos[gj])
}
