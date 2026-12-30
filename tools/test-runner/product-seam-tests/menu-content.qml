// Headless component probe for the MenuPanelContent seam.
//
// Instantiates the extracted panel content directly under a plain Item host
// with injected window-safe singletons and component stand-ins. No
// PanelWindow/LayerSurface/OverlayWindow is loaded.
import QtQuick
import qs.features.menu

Item {
  id: probe
  width: 400
  height: 600
  property QtObject deps: null
  property var panel: null

  Component.onCompleted: {
    try {
      const comp = Qt.createComponent(Qt.resolvedUrl('features/menu/MenuPanelContent.qml'))
      kv('componentStatus', comp.status)
      kv('componentError', comp.errorString())
      for (const e of comp.errors) kv('compError', e.lineNumber + ':' + e.columnNumber + ' ' + e.toString())
      if (comp.status === Component.Ready) {
        const obj = comp.createObject(probe, {
          deps: probe.deps,
          objectName: 'menu-content',
          maxHeight: 600
        })
        probe.panel = obj
        kv('constructed', obj !== null)
        kv('objectName', obj ? obj.objectName : '')
        kv('maxHeight', obj ? obj.maxHeight : -1)
        kv('hasApplyFrameState', obj !== null && typeof obj.applyFrameState === 'function')
        kv('hasProbeSnapshot', obj !== null && typeof obj.probeSnapshot === 'function')
        kv('hasFocusFilter', obj !== null && typeof obj.focusFilter === 'function')
      }
    } catch (e) {
      kv('probe.error', e && e.message ? e.message : String(e))
    }
    console.log('##DONE##')
  }

  function kv(key, value) {
    console.log('##KV## ' + key + '=' + String(value).replace(/\n/g, '\\n'))
  }
}
