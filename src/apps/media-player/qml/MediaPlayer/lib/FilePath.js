// Pure local path decoding for media-player URLs. The folder model hands out
// file: URLs and the window's open verbs accept both bare absolute paths and
// encoded URLs; this is the single decoding rule shared by the folder strips
// and the window. No input is mutated.
.pragma library

function pathOf(fileUrl) {
  const u = String(fileUrl ?? "")
  if (u === "") return ""
  const cut = u.indexOf("://")
  const raw = cut < 0 ? u : u.substring(cut + 3)
  try {
    return decodeURIComponent(raw)
  } catch (err) {
    // A bare "%" in a file name is not a valid escape and decodeURIComponent
    // throws on it; the raw remainder is the path as the url spelled it,
    // which is the honest answer rather than no answer.
    return raw
  }
}
