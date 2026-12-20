pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// The coordinator-observed node set in the shape the shell's
// AudioNodes published: QS-style node objects projected from the
// coordinator's descriptor snapshot. Each projected node carries
// id (PipeWire global id, the join key every row already uses),
// name, properties (the backend node's property map), isSink /
// isStream (derived from media.class), audio {volume, muted,
// channels} (the shape reads today expect null-safe), and the
// backend ref. Links project likewise from the coordinator's
// link descriptors. `rev` bumps on every wholesale publish so
// bindings re-read; list identity uses MixerModel.stableList in
// the controller exactly as before.
QtObject {
  id: root

  property int rev: 0
  property var nodes: []
  property var linkValues: []

  function publish(nodesJson, linksJson) {
    const list = []
    const src = Array.isArray(nodesJson) ? nodesJson : []
    for (let i = 0; i < src.length; i++) {
      const n = src[i]
      if (n === null || n === undefined || typeof n !== "object")
        continue
      const props = n.properties !== null && typeof n.properties === "object"
        ? n.properties : ({})
      const mediaClass = String(n.mediaClass ?? props["media.class"] ?? "")
      const isStream = mediaClass.startsWith("Stream/")
      const isSink = n.isSink === true
        || (!isStream && mediaClass.indexOf("Sink") >= 0)
      const channels = Array.isArray(n.channelVolumes) ? n.channelVolumes : []
      list.push({
        id: n.id,
        name: String(n.name ?? props["node.name"] ?? ""),
        properties: props,
        isSink: isSink,
        isStream: isStream,
        state: String(n.state ?? ""),
        audio: {
          volume: Number(n.volume ?? 0),
          muted: n.muted === true,
          channels: n.channelMap !== undefined ? n.channelMap : []
        },
        channelVolumes: channels,
        channelNames: Array.isArray(n.channelNames) ? n.channelNames : [],
        ref: String(n.ref ?? ""),
        description: String(n.description ?? props["node.description"] ?? ""),
        targetRef: String(n.targetRef ?? "")
      })
    }
    root.nodes = list
    const byRef = ({})
    for (let i = 0; i < list.length; i++)
      byRef[String(list[i].ref)] = list[i]
    const links = []
    const lsrc = Array.isArray(linksJson) ? linksJson : []
    for (let i = 0; i < lsrc.length; i++) {
      const l = lsrc[i]
      if (l === null || l === undefined || typeof l !== "object")
        continue
      // The link projections read link.source/link.target as node
      // objects (the QS PwLink shape); resolve the coordinator's
      // node refs to the projected descriptors above.
      links.push({
        id: l.id,
        ref: String(l.ref ?? ""),
        source: byRef[String(l.outputNodeRef ?? "")] ?? null,
        target: byRef[String(l.inputNodeRef ?? "")] ?? null,
        outputNodeRef: String(l.outputNodeRef ?? ""),
        inputNodeRef: String(l.inputNodeRef ?? ""),
        outputPortRef: String(l.outputPortRef ?? ""),
        inputPortRef: String(l.inputPortRef ?? ""),
        state: String(l.state ?? "")
      })
    }
    root.linkValues = links
    root.rev++
  }

  // Kept for call-site compatibility with the shell tracker: the
  // coordinator owns the single observation, so handles are inert
  // tokens the controller already releases symmetrically.
  function observeSet(owner) { return ({ owner: String(owner ?? "") }) }
  function observe(owner, node) { return null }
  function release(handle) {}
}
