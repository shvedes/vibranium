// The sharded option store the two settings singletons publish.
//
// An option write republishes the shard map the key lives in, not the whole
// option set, so a binding on one option does not re-evaluate on every
// unrelated write. Both stores shard the same way and the rule lives here
// once: a second copy is how the two start disagreeing about which shard a
// key lands in, which reads on screen as a binding that never fires.
//
// The shard count is eight because the index is the low three bits of a
// polynomial over the key string. The keys are catalog literals, so the
// mapping is a pure function of that string and never changes for a key.
//
// The owner is the QML singleton itself: its `_shard0`..`_shard7` properties
// are the reactive state, and assigning one is what publishes the new map.
// `memo` is the caller's own `_shardMemo` cache.
//
// Pure JS, pragma library, no Qt imports - unit-drivable like the rest of
// common/.
.pragma library

// The shard a key lives in, memoized in the caller's cache. Every binding
// evaluation asking for the same key is then a lookup rather than a hash
// over the whole string.
function shardOf(memo, key) {
  const s = String(key)
  const hit = memo[s]
  if (hit !== undefined) return hit
  let h = 0
  for (let i = 0; i < s.length; i++)
    h = (h * 31 + s.charCodeAt(i)) & 7
  memo[s] = h
  return h
}

// The shard map a key lives in. Reading it is what a caller's binding ends
// up depending on - no separate touch is needed, because the read that
// fetches the value is the dependency.
function shardMap(owner, memo, key) {
  const s = shardOf(memo, key)
  if (s === 0) return owner._shard0
  if (s === 1) return owner._shard1
  if (s === 2) return owner._shard2
  if (s === 3) return owner._shard3
  if (s === 4) return owner._shard4
  if (s === 5) return owner._shard5
  if (s === 6) return owner._shard6
  return owner._shard7
}

// One key written into its shard map. The map is copied rather than mutated
// in place: the property assignment is what publishes the write, and a
// mutation would leave every binding on that shard looking unchanged.
function put(owner, memo, key, value) {
  const s = shardOf(memo, key)
  const m = Object.assign({}, shardMap(owner, memo, key))
  m[key] = value
  if (s === 0) owner._shard0 = m
  else if (s === 1) owner._shard1 = m
  else if (s === 2) owner._shard2 = m
  else if (s === 3) owner._shard3 = m
  else if (s === 4) owner._shard4 = m
  else if (s === 5) owner._shard5 = m
  else if (s === 6) owner._shard6 = m
  else owner._shard7 = m
}

// Every map replaced at once: the loaded option set, refilled into the
// shard each key belongs to. The unfilled shards take a fresh empty map so
// a key the new set no longer carries cannot survive the load.
function replaceAll(owner, memo, map) {
  const s = [{}, {}, {}, {}, {}, {}, {}, {}]
  for (const k in map) s[shardOf(memo, k)][k] = map[k]
  owner._shard0 = s[0]
  owner._shard1 = s[1]
  owner._shard2 = s[2]
  owner._shard3 = s[3]
  owner._shard4 = s[4]
  owner._shard5 = s[5]
  owner._shard6 = s[6]
  owner._shard7 = s[7]
}
