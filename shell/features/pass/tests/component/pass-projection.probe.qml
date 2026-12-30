// Headless component probe for the standalone Pass projection seam.
//
// Imports qs.features.pass through PassProjection.qml ONLY (no
// qs.features.menu, no PanelWindow/OverlayWindow). Five facts are injected, a
// recording MenuSink captures the two published pages and their provider/API
// table, and a recording secret sink captures the credential exit path.
import QtQuick
import qs.features.pass

Item {
  id: probe
  width: 1
  height: 1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  property var published: ({})
  property var order: []
  property var jumped: ""
  property var fedHandles: []
  property var droppedHandles: []
  property var notifications: []
  property var started: []
  property var closedEdges: 0
  property var finished: []
  property var sink: null
  property var secretSink: null
  property var verbs: []

  // Headless transport stand-in: no wl-copy daemon in offscreen tests.
  // Production PassProjection uses ["wl-copy", "--sensitive", "--type", "text/plain"].
  property var clipboardCmd: ["true"]

  PassProjection {
    id: proj
    entries: [
      { path: "mail/gmail", dir: "mail", name: "gmail" },
      { path: "bank", dir: "", name: "bank" }
    ]
    allDirs: ["empty", "mail"]
    gitReady: true
    passBinary: "present"
    initialized: true

    clipboardCommand: probe.clipboardCmd
    menuSink: probe.sink
    secretSink: probe.secretSink
    storeSink: ({
      moveEntry: (a, b) => { probe.verbs.push("move:" + a + "->" + b); return true },
      createFolder: p => { probe.verbs.push("folder:" + p); return true },
      insertEntry: (p, s, f) => { probe.verbs.push("insert:" + p); return true },
      generateEntry: (p, f) => { probe.verbs.push("generate:" + p); return true },
      requestDelete: p => { probe.verbs.push("delete:" + p); return true }
    })

    onCopyStarted: (handle, command) => probe.started.push({ handle: handle, command: command })
    onStdinClosed: probe.closedEdges++
    onCopyFinished: (handle, error) => probe.finished.push({ handle: handle, error: error })
  }

  // Condition-driven stage advance: each stage waits on the projection's own
  // observable signals and deferred publish edges, never a fixed sleep.
  function stage1() {
    kv("publishCount", proj.publishCount)
    kv("order", probe.order.join(","))
    kv("menu.title", probe.published["pass-menu"].page.title)
    kv("vault.title", probe.published["pass-vault"].page.title)
    kv("menu.index", probe.published["pass-menu"].index)
    kv("menu.items", probe.published["pass-menu"].page.items.map(i => i.id).join(","))
    kv("browse.sub", probe.published["pass-menu"].page.items[0].sub)
    kv("browse.page", probe.published["pass-menu"].page.items[0].page)
    kv("vault.items", probe.published["pass-vault"].page.items.map(i => i.id).join(","))
    kv("fileGroup.children", probe.published["pass-vault"].page.items[3].children.map(i => i.id).join(","))
    kv("fileGroup.delCommand", probe.published["pass-vault"].page.items[3].delCommand)
    kv("page.maxHeight", probe.published["pass-vault"].page.opts.maxHeight)
    kv("api.kind", typeof probe.published["pass-vault"].api.provider)

    const api = probe.published["pass-vault"].api
    kv("provider.foreign", api.provider("other:row") === null)
    kv("provider.delete.accent", api.provider("pass:delete:bank").iconAccent())
    kv("provider.delete.confirm", api.provider("pass:delete:bank").runConfirm({ value: "bank" }))
    kv("provider.create.flow", typeof api.provider("pass:create-file:root").runFlow)
    kv("provider.dir.forget", api.provider("pass:dir:mail").forget("mail"))
    kv("verbs.afterProviders", probe.verbs.join(","))

    api.provider("pass:create-folder:root").runFlow(
      { id: "pass:create-folder:root", uid: "u1" }, { "0": "work" })
    api.provider("pass:create-file:root").runFlow(
      { id: "pass:create-file:root", uid: "u2" }, { "0": "notes", "1": "enter", "2": "pw" })
    kv("verbs.afterFlows", probe.verbs.join(","))

    // Flush the landing publish, then verify an identical fact signature
    // skips republish.
    proj._publishArmed = true
    proj._publish()
    const baseline = proj.publishCount
    proj._schedulePublish()
    proj._publish()
    kv("publishCountBeforeNoop", baseline)
    kv("publishCountAfterNoop", proj.publishCount)
    Qt.callLater(stage2)
  }

  function stage2() {
    proj.gitReady = false
    Qt.callLater(stage3)
  }

  function stage3() {
    kv("menuNoGit", probe.published["pass-menu"].page.items.map(i => i.id).join(","))
    kv("publishCountAfterGit", proj.publishCount)
    proj.passBinary = "missing"
    Qt.callLater(stage4)
  }

  function stage4() {
    kv("warningMenu", probe.published["pass-menu"].page.items[0].id)
    kv("warningVault", probe.published["pass-vault"].page.items[0].id)
    proj.summon()
    kv("jumped", probe.jumped)

    kv("copyAccepted", proj.copySecret("pass:r:mail/gmail"))
    kv("copyRejectedWhileRunning", proj.copySecret("pass:r:bank"))
    kv("startedCount", probe.started.length)
    kv("startedHandle", probe.started[0].handle)
    kv("startedCommand", probe.started[0].command.join("|"))
    // copyStarted fires before Process reaches exec; onStarted is the feed
    // edge, so advance on stdinClosed rather than a timer.
    proj.stdinClosed.connect(stage5)
  }

  function stage5() {
    kv("fedHandles", probe.fedHandles.join(","))
    kv("closedEdges", probe.closedEdges)
    kv("secretHandlesAfterFeed", proj._secretHandles.join(","))
    proj.copyFinished.connect(stage6)
  }

  function stage6() {
    kv("droppedHandles", probe.droppedHandles.join(","))
    kv("copyIdle", proj.copyIdle())
    kv("finishedHandle", probe.finished.length ? probe.finished[0].handle : "")
    console.log("##DONE##")
  }

  Component.onCompleted: {
    probe.sink = {
      buildDynamicPage: (id, title, width, items, opts) => ({
        id: id, title: title, width: width, items: items, opts: opts
      }),
      injectPage: (page, api, index) => {
        probe.published[page.id] = { page: page, api: api, index: index }
        probe.order.push(page.id)
      },
      jumpTo: (id, row) => { probe.jumped = id + ":" + row },
      resetFlow: item => { probe.verbs.push("resetFlow:" + item.uid) },
      panel: null,
      frame: null
    }

    probe.secretSink = {
      // The real SecretStore.feed drops the slot before handing bytes to the
      // sink; the projection writes them to the child's stdin and closes it.
      feed: (handle, cb) => {
        probe.fedHandles.push(handle)
        cb("s3cret-value")
        return true
      },
      drop: handle => probe.droppedHandles.push(handle),
      notify: (summary, body) => probe.notifications.push(summary + ":" + body)
    }

    try {
      proj._publishArmed = true
      proj._publish()
      Qt.callLater(stage1)
    } catch (e) {
      kv("probe.error", e && e.message ? e.message : String(e))
      console.log("##DONE##")
    }
  }
}
