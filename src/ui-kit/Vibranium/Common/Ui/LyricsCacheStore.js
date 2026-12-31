.pragma library

// The one lyrics-cache object, held in its own library so every
// NowPlaying instance can share it. NowPlaying.js is loaded under two
// URLs in the shell (qs.common for the seeding owners, the
// Vibranium.Common.Ui module file for LyricsPane), and QML gives each
// URL its own library globals - a cache kept in NowPlaying's own
// globals would split seeding from reading. This file is only ever
// reached through the Ui module import, so there is exactly one such
// instance however NowPlaying itself was loaded. The cache functions
// (keying, TTL, pruning) stay in NowPlaying.js; this file owns only
// the storage object they all operate on.
var _cache = {}

function cache() {
  return _cache
}

function clear() {
  for (const k in _cache) delete _cache[k]
}
