// Production-wiring parity probe for the resident Pass singleton.
//
// Loads the REAL qs.features.pass singleton (with its MenuSink/PassProjection
// adapters) and observes the two pages the production adapter injects into
// Menu, plus the singleton's public projection/verb surface and copy state.
// No MenuView/PanelWindow is constructed: only the singleton's own page
// publication path is exercised.
import QtQuick
import Quickshell
import qs.common
import qs.features.menu
import qs.features.pass

Item {
  id: probe
  width: 1
  height: 1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  Component.onCompleted: {
    try { run() } catch (e) {
      kv("probe.error", e && e.message ? e.message : String(e))
    }
    console.log("##DONE##")
  }

  function run() {
    kv("tag", Pass.tag)
    kv("menuPage", Pass.menuPage)
    kv("vaultPage", Pass.vaultPage)
    kv("facadeReady", Pass.facadeReady)
    kv("ownsFrameClosed", Pass.ownsFrame())
    kv("copyIdle", Pass.copyIdle())
    const raw = IpcRouter.invoke('v1:{"v":1,"kind":"call","argv":["pass","status"],"literalFrom":null}')
    const status = JSON.parse(String(raw).slice(3))
    kv("status.ok", status.ok)
    kv("status.page", status.data.page)
    kv("status.pass", status.data.pass)
    kv("status.controller", status.data.controller)

    // The real singleton's productionMenuSink injects both pages into the
    // real Menu gateway through PassProjection. This is the observable
    // production-wiring parity assertion.
    kv("before.menu", Menu.hasDynamicPage(Pass.menuPage))
    kv("before.vault", Menu.hasDynamicPage(Pass.vaultPage))
    Pass._publishArmed = true
    Pass._publish()
    kv("publishedMenu", Menu.hasDynamicPage(Pass.menuPage))
    kv("publishedVault", Menu.hasDynamicPage(Pass.vaultPage))
    kv("published.menuItems", Menu._dynamicPages[Pass.menuPage].items.map(r => r.id).join(","))
    kv("published.vaultItems", Menu._dynamicPages[Pass.vaultPage].items.map(r => r.id).join(","))
    kv("published.providerApi", typeof Menu.dynamicApi(Pass.vaultPage).provider)

    kv("projection.menuRows", Pass._menuRows().map(r => r.id).join(","))
    kv("projection.vaultFirst", Pass._vaultRows()[0].id)
    kv("projection.provider", typeof Pass._surfaceForId("pass:delete:mail/gmail").runConfirm)
    kv("projection.sig", Pass._publishSig())
    kv("pageFacts.keys", Object.keys(Pass.pageFacts).sort().join(","))
    const warning = Pass._menuRows()[0]
    kv("warning.type", warning.type)
    kv("warning.enabled", warning.enabled)
    kv("warning.label", warning.label)
  }
}
