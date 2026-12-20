import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  function emit(k, v) { console.log("KV " + k + "=" + v) }

  property string dir: String(VbHost.env("HOST_TEST_DIR"))
  property bool notifyDone: false
  property bool pulseDone: false

  Connections {
    target: VbHost
    function onActionInvoked(id, actionKey) {
      emit("notify_action_id", String(id))
      emit("notify_action_key", String(actionKey))
      root.notifyDone = true
      root.finishIfReady()
    }
    function onPulseSinkInputResolved(requestId, index) {
      if (requestId !== 1) return
      emit("pulse_index", String(index))
      root.pulseDone = true
      root.finishIfReady()
    }
  }

  Timer {
    id: timeout
    interval: 6000
    onTriggered: { emit("timeout", "1"); Qt.quit() }
  }

  function finishIfReady() {
    if (!root.notifyDone || !root.pulseDone) return
    emit("DONE", "host-apis")
    timeout.stop()
    Qt.quit()
  }

  Component.onCompleted: {
    const base = root.dir + "/api"
    const mk = VbHost.makeDirectory(base)
    emit("mk_ok", String(mk.ok))
    emit("mk_isDir", String(VbHost.statPath(base).isDir))
    emit("mk_twice_ok", String(VbHost.makeDirectory(base).ok))
    const s = VbHost.statPath(base)
    emit("stat_exists", String(s.exists))
    emit("stat_isDir", String(s.isDir))
    emit("stat_missing_exists", String(VbHost.statPath(base + "/missing").exists))
    emit("mk_relative_ok", String(VbHost.makeDirectory("relative/path").ok))

    emit("rm_ok", String(VbHost.removeFile(root.dir + "/probe/rm.txt").ok))
    emit("rm_gone", String(!VbHost.statPath(root.dir + "/probe/rm.txt").exists))
    emit("rm_missing_ok", String(VbHost.removeFile(root.dir + "/probe/no-such").ok))
    const rms = VbHost.removeFiles([
      root.dir + "/probe/a.txt", root.dir + "/probe/b.txt"])
    emit("rms_ok", String(rms.ok))
    emit("rms_gone", String(!VbHost.statPath(root.dir + "/probe/b.txt").exists))

    VbHost.clipboardText = "hello-host"
    emit("clip_text", VbHost.clipboardText)
    emit("clip_has_plain", String(VbHost.clipboardMimeTypes().indexOf("text/plain") !== -1))

    const copied = VbHost.copyImageFile(root.dir + "/probe/tiny.png")
    emit("copy_image_ok", String(copied.ok))
    emit("copy_image_mime", String(VbHost.clipboardMimeTypes().indexOf("image/png") !== -1))
    const saved = VbHost.saveClipboardData("image/png", base + "/saved.png")
    emit("save_data_ok", String(saved.ok))
    emit("save_data_size", String(VbHost.statPath(base + "/saved.png").size))
    emit("save_data_bad_ok", String(VbHost.saveClipboardData("application/x-nope", base + "/none").ok))

    VbHost.setClipboardText("reset")
    const uris = VbHost.setClipboardUris([
      root.dir + "/probe/tiny.png", "/tmp/a b.png"])
    emit("uris_ok", String(uris.ok))
    const uriList = VbHost.clipboardTextForMime("text/uri-list")
    emit("uris_has_png", String(uriList.indexOf("file://" + root.dir + "/probe/tiny.png") !== -1))
    emit("uris_has_space", String(uriList.indexOf("file:///tmp/a%20b.png") !== -1))
    VbHost.setClipboardText("plain-final")
    emit("clip_text_final", VbHost.clipboardText)

    IconIndex.scan(root.dir + "/probe/icons")
    emit("wallpaper_missing_ok", String(VbHost.setWallpaper(root.dir + "/probe/missing.png")))
    emit("wallpaper_set_ok", String(VbHost.setWallpaper(root.dir + "/probe/tiny.png")))
    emit("launch_ok", String(VbHost.launchDesktopEntry("vb-host-probe.desktop", [], "")))
    VbHost.resolvePulseSinkInput(1)

    const nid = VbHost.notify("Host API", "Body", "", "normal",
      ["default", "Open"], 3000, "Vibranium Test", 99)
    emit("notify_id", String(nid))
    iconPoll.start()
    timeout.start()
  }

  Timer {
    id: iconPoll
    interval: 20
    repeat: true
    onTriggered: {
      if (!IconIndex.ready) return
      stop()
      emit("icons_ready", String(IconIndex.ready))
      emit("icons_count", String(IconIndex.count))
      emit("icons_name", String(IconIndex.raw["probe"] !== undefined))
      emit("icons_raw_nonewline", String(String(IconIndex.raw["probe"] ?? "").indexOf("\n") === -1))
      emit("icons_url_file", String(IconIndex.fileUrl("probe").indexOf("file://") === 0))
    }
  }
}
