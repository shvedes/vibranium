pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import "MixerModel.js" as Model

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
  // Reuse one projected node object per PipeWire id so a live volume/mute
  // update reaches existing delegates without rebuilding the rows. Bindings
  // that read the node listen to `rev` for the change.
  property var _byId: ({})

  // The live projected node for a node value handed to a delegate. A
  // Repeater turns the JS object passed through its model into a copy, so
  // delegate reads of `audio` or `channelVolumes` would stay frozen at
  // creation time. Resolve the shared projection by PipeWire id instead.
  function live(node) {
    if (node === null || node === undefined) return null
    const key = String(node.id ?? "")
    if (key === "") return null
    const found = root._byId[key]
    return found !== null && found !== undefined ? found : null
  }

  function publish(nodesJson, linksJson) {
    const list = []
    const src = Array.isArray(nodesJson) ? nodesJson : []
    const previous = root._byId !== null && typeof root._byId === "object" ? root._byId : ({})
    const nextById = ({})
    for (let i = 0; i < src.length; i++) {
      const n = src[i]
      if (n === null || n === undefined || typeof n !== "object")
        continue
      const props = n.properties !== null && typeof n.properties === "object"
        ? n.properties : ({})
      const mediaClass = String(n.mediaClass ?? props["media.class"] ?? "")
      const isStream = mediaClass.startsWith("Stream/")
      // Audio nodes only: MIDI bridges and dummy drivers carry no audio
      // controls and must not appear in the device or stream lists.
      const isAudio = mediaClass.startsWith("Audio/")
        || mediaClass.startsWith("Stream/Output/Audio")
        || mediaClass.startsWith("Stream/Input/Audio")
      // A playback stream (Stream/Output/*) is on the sink side; a capture
      // stream (Stream/Input/*) is on the source side. Devices keep the
      // media-class fallback for Audio/Sink.
      const isSink = n.isSink === true
        || (isStream ? mediaClass.startsWith("Stream/Output/")
                     : mediaClass.indexOf("Sink") >= 0)
      const channels = Array.isArray(n.channelVolumes) ? n.channelVolumes : []
      const channelMap = Array.isArray(n.channelMap) ? n.channelMap : []
      const level = Model.nodeLevelFromProps(n.volume, n.volumeKnown === true, channels)
      const muted = n.muted === true
      const channelLevels = Model.channelLevels(channels)
      const key = String(n.id ?? "")
      const old = key !== "" ? previous[key] : null
      let projected = old
      if (projected !== null && projected !== undefined && typeof projected === "object") {
        projected.id = n.id
        projected.name = String(n.name ?? props["node.name"] ?? "")
        projected.properties = props
        projected.isSink = isSink
        projected.isStream = isStream
        projected.state = String(n.state ?? "")
        if (isAudio) {
          if (projected.audio === null || projected.audio === undefined)
            projected.audio = {}
          projected.audio.volume = level
          projected.audio.muted = muted
          projected.audio.channels = channelMap
          projected.audio.volumes = channelLevels
        } else {
          projected.audio = null
        }
        projected.channelVolumes = channels
        projected.channelNames = Array.isArray(n.channelNames) ? n.channelNames : []
        projected.ref = String(n.ref ?? "")
        projected.description = String(n.description ?? props["node.description"] ?? "")
        projected.targetRef = String(n.targetRef ?? "")
      } else {
        projected = {
          id: n.id,
          name: String(n.name ?? props["node.name"] ?? ""),
          properties: props,
          isSink: isSink,
          isStream: isStream,
          state: String(n.state ?? ""),
          audio: isAudio ? {
            volume: level,
            muted: muted,
            channels: channelMap,
            volumes: channelLevels
          } : null,
          channelVolumes: channels,
          channelNames: Array.isArray(n.channelNames) ? n.channelNames : [],
          ref: String(n.ref ?? ""),
          description: String(n.description ?? props["node.description"] ?? ""),
          targetRef: String(n.targetRef ?? "")
        }
      }
      if (key !== "") nextById[key] = projected
      list.push(projected)
    }
    root._byId = nextById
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
