.pragma library

.import "../Vibranium/Common/Core/text/Format.js" as Format
.import "../Vibranium/Common/Core/text/Duration.js" as Duration

var _sectionTitles = {
  general: "File",
  image: "Image",
  video: "Video",
  audio: "Audio",
  text: "Subtitles",
  other: "Other",
  menu: "Chapters"
}

var _fieldLabels = {
  CompleteName: "Path",
  CodecID: "Codec ID",
  CodecID_Compatible: "Compatible codecs",
  InternetMediaType: "MIME type",
  Format_Info: "Format description",
  Encoded_Application: "Writing application",
  Encoded_Library: "Writing library",
  Track_Position: "Track number",
  ChannelPositions: "Channel positions",
  Compression_Mode: "Compression mode",
  HDR_Format: "HDR format",
  colour_primaries: "Color primaries",
  transfer_characteristics: "Transfer characteristics",
  matrix_coefficients: "Matrix coefficients",
  colour_range: "Color range"
}

function _text(value) {
  switch (typeof value) {
    case "string": return value.trim()
    case "number": case "boolean": return String(value)
    default: return ""
  }
}

function _payloadField(key) {
  const name = key.toLowerCase().replace(/[^a-z0-9]/g, "")
  const lyrics = /lyrics|^(?:uslt|sylt)/.test(name)
  const artwork = /^(?:covr|cover(?:art|image|data|type|description|mime|$)|artwork|albumart(?!ist)|apic|metadatablockpicture|attachedpic|picture|thumbnail)/.test(name)
  return lyrics || artwork
}

function _payloadTrack(track, type) {
  if (type !== "image" && type !== "video" && type !== "text" && type !== "other") return false
  const purpose = _text(track.Type)
  if (_payloadField(purpose) || /\bcover\b/i.test(purpose)) return true
  if (type === "text") return /^(?:(?:synchronized|unsynchronized|synced|unsynced) )?lyrics$/i.test(_text(track.Title))
  return /(?:^|\W)(?:apic|covr|attached[_ -]pic|flac picture)(?:\W|$)/i.test(_text(track.MuxingMode))
}

function parse(text) {
  let doc = null
  try {
    doc = JSON.parse(String(text))
  } catch (err) {
    return null
  }
  const media = doc && doc.media
  const tracks = media && media.track
  if (!Array.isArray(tracks)) return null

  const clean = []
  let hasArtwork = false
  for (const track of tracks) {
    const type = _text(track && track["@type"]).toLowerCase()
    if (type === "") continue
    if (_payloadTrack(track, type)) {
      if (type === "image" || type === "video") hasArtwork = true
      continue
    }
    const fields = Object.assign(Object.create(null), track.extra, track)
    delete fields.extra
    for (const key of Object.keys(fields)) {
      if (_payloadField(key) || _text(fields[key]) === "") delete fields[key]
    }
    clean.push(fields)
  }
  return clean.length > 0 ? { tracks: clean, hasArtwork: hasArtwork } : null
}

function _dimensions(track) {
  const w = _text(track.Width).replace(/\s*pixels$/i, "")
  const h = _text(track.Height).replace(/\s*pixels$/i, "")
  return w !== "" && h !== "" ? w + "x" + h : ""
}

function _measurement(value, scale, unit) {
  const number = Number(value)
  return Number.isFinite(number) && number > 0
    ? String(Math.round(number * scale * 1000) / 1000) + " " + unit : ""
}

function _format(track) {
  const format = _text(track.Format)
  const profile = _text(track.Format_Profile)
  if (format !== "" && profile !== "") return format + " (" + profile + ")"
  return _text(track.Format_String) || format || profile
}

function _value(track, key) {
  // Full JSON includes a formatted field for units, flags and language codes.
  return _text(track[key + "_String"]) || _text(track[key])
}

function _duration(track) {
  const formatted = _text(track.Duration_String)
  if (formatted !== "") return formatted
  return Number(track.Duration) > 0 ? Duration.formatClock(track.Duration) : ""
}

function _label(key) {
  const timestamp = /^_(\d+)_(\d\d)_(\d\d)_(\d\d\d)$/.exec(key)
  if (timestamp !== null) return timestamp.slice(1, 4).join(":") + "." + timestamp[4]
  if (Object.prototype.hasOwnProperty.call(_fieldLabels, key)) return _fieldLabels[key]
  const words = key.replace(/([A-Z]+)([A-Z][a-z])/g, "$1 $2")
    .replace(/([a-z0-9])([A-Z])/g, "$1 $2").replace(/_+/g, " ").trim()
  return words.charAt(0).toUpperCase() + words.substring(1)
}

function _additionalField(key, track) {
  if (key.startsWith("@")) return false
  if (["Count", "StreamCount", "StreamKind", "StreamKindID", "Chapters_Pos_Begin",
       "Chapters_Pos_End", "FileName", "FileNameExtension", "FolderName"].includes(key)) return false
  if (/(?:_String\d*|_(?:Format_(?:WithHint_)?List|Codec_List))$/.test(key)) return false
  if (key === "Format_Commercial" && track[key] === track.Format) return false
  if (key === "Track" && track[key] === track.Title) return false
  return true
}

function _sectionRows(track, type, hasArtwork) {
  const rows = []
  const used = new Set()

  function add(label, keys, value) {
    for (const key of keys) used.add(key)
    const display = _text(value === undefined ? _value(track, keys[0]) : value)
    if (display !== "") rows.push({ label: label, value: display })
  }

  if (type === "general") {
    add("File size", ["FileSize"], Format.formatBinaryFileSize(Number(track.FileSize)))
    add("Format", ["Format", "Format_Profile"], _format(track))
    add("Duration", ["Duration"], _duration(track))
    add("Overall bitrate", ["OverallBitRate"], _measurement(track.OverallBitRate, 0.001, "kb/s"))
    add("Modified", ["File_Modified_Date_Local", "File_Modified_Date"],
      track.File_Modified_Date_Local || track.File_Modified_Date || "")
    add("Created", ["Encoded_Date"])
    add("Title", ["Title"])
    add("Artist", ["Performer"])
    add("Album", ["Album"])
    if (hasArtwork) used.add("ImageCount")
  } else {
    if (type !== "image")
      add("Format", ["Format", "Format_Profile"], _format(track))
    add("Codec ID", ["CodecID"])
    const dimensions = _dimensions(track)
    if (dimensions !== "") add("Resolution", ["Width", "Height"], dimensions)
    if (type === "video" || type === "image") {
      add("Frame rate", ["FrameRate"], _measurement(track.FrameRate, 1, "fps"))
      add("Display aspect", ["DisplayAspectRatio"])
      add("Pixel aspect", ["PixelAspectRatio"])
      add("Color space", ["ColorSpace"])
      add("Chroma", ["ChromaSubsampling"])
      add("HDR", ["HDR_Format"])
    }
    if (type === "audio") {
      add("Channels", ["Channels"])
      add("Channel layout", ["ChannelLayout"])
      add("Sample rate", ["SamplingRate"], _measurement(track.SamplingRate, 0.001, "kHz"))
    }
    add("Bit depth", ["BitDepth"], _measurement(track.BitDepth, 1, "bit"))
    add("Compression", ["Compression_Mode", "Format_Compression"],
      [_value(track, "Compression_Mode"), _value(track, "Format_Compression")].filter(Boolean).join(" · "))
    add("Duration", ["Duration"], _duration(track))
    add("Bitrate", ["BitRate"], _measurement(track.BitRate, 0.001, "kb/s"))
    add("Language", ["Language"])
    add("Title", ["Title"])
  }

  for (const key of Object.keys(track)) {
    if (used.has(key) || !_additionalField(key, track)) continue
    const value = _value(track, key)
    if (value !== "") rows.push({ label: _label(key), value: value })
  }
  return rows
}

function sections(data) {
  if (!data || !Array.isArray(data.tracks)) return []

  // Preserve order within a track kind. Unknown kinds still contribute their
  // fields after the standard groups.
  const groups = new Map()
  for (const track of data.tracks) {
    const type = _text(track["@type"]).toLowerCase()
    const rows = _sectionRows(track, type, data.hasArtwork)
    if (rows.length === 0) continue
    if (!groups.has(type)) groups.set(type, [])
    groups.get(type).push(rows)
  }

  const out = []
  const types = new Set(Object.keys(_sectionTitles).concat(Array.from(groups.keys())))
  for (const type of types) {
    const group = groups.get(type)
    if (group === undefined) continue
    const title = Object.prototype.hasOwnProperty.call(_sectionTitles, type)
      ? _sectionTitles[type] : _label(type)
    for (let i = 0; i < group.length; i++) {
      out.push({
        title: group.length > 1 ? title + " " + (i + 1) : title,
        rows: group[i]
      })
    }
  }
  return out
}
