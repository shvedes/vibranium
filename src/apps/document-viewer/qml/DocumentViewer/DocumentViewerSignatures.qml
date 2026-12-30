pragma ComponentBehavior: Bound

import QtQml
import DocumentViewer 1.0
import "DocumentViewerUtils.js" as Utils

// Signature dialog state, draft strokes, saved-signature library, key validation
// and placement verbs for the Document Viewer. All authoritative state stays on
// the window holder (win); this component owns only signature actions.
QtObject {
  id: signatures

  required property var win

  function _validateStoredSigningKey() {
    if (!win.signingSupported || String(win.signatureCertPath).trim() === "") {
      win.signatureKeyValid = false
      win.signatureKeySubject = ""
      return false
    }
    const res = vbDocumentViewer.validateSigningKey(String(win.signatureCertPath),
      String(win.signatureKeyPath), String(win.signatureKeyPassword))
    if (res?.ok === true) {
      win.signatureKeySubject = String(res.subject ?? "")
      win.signatureKeyValid = true
      return true
    }
    win.signatureKeySubject = ""
    win.signatureKeyValid = false
    return false
  }

  function _hasStroke(value) {
    const strokes = win._deepList(value)
    for (let i = 0; i < strokes.length; i++) {
      const pts = win._list(strokes[i])
      if (pts.length >= 2) return true
    }
    return false
  }

  function _signatureFingerprint(item) {
    return JSON.stringify({
      kind: String(item.kind ?? ""),
      text: String(item.text ?? ""),
      style: String(item.style ?? ""),
      color: String(item.color ?? ""),
      aspect: Number(item.aspect) || 0,
      strokes: win._deepList(item.strokes)
    })
  }

  function openSignatureDialog(fromWidget, keepPlace) {
    if (keepPlace !== true) win._sigPlace = null
    if (fromWidget !== true) win.pendingSignatureWidget = null
    win.dialogData = {}
    win.dlgText = String(win.signatureText ?? "")
    win.dlgStyle = String(win.signatureStyle ?? "script")
    win.dlgColor = String(win.signatureColor ?? "#1d1d1d")
    win.dlgSigKind = win.signatureKind === "drawn" ? "drawn"
      : (win.signatureKind === "key" ? "key" : "typed")
    win.dlgStrokes = win._deepList(win.signatureStrokes)
    win.dlgSigAspect = win.signatureAspect > 0.2 ? win.signatureAspect : 3.0
    win.dlgKeyCert = String(win.signatureCertPath ?? "")
    win.dlgKeyKey = String(win.signatureKeyPath ?? "")
    win.dlgKeyPassword = String(win.signatureKeyPassword ?? "")
    win.dlgKeyReason = String(win.signatureKeyReason ?? "")
    win.dlgKeyLocation = String(win.signatureKeyLocation ?? "")
    win.dlgKeySubject = win.signatureKeyValid ? String(win.signatureKeySubject ?? "") : ""
    win.dlgKeyError = ""
    win.dlgSavedIndex = -1
    win.sigRev++
    win.activeDialog = "signature"
  }

  function sigPickKind(kind) {
    win.dlgSigKind = kind === "drawn" ? "drawn"
      : (kind === "key" ? "key" : "typed")
    win.dlgSavedIndex = -1
    win.dlgKeyError = ""
    win.sigRev++
  }

  function pickSigningCert() {
    win._startPicker("Choose signing certificate", [
      { name: "Certificate files - PKCS#12 or PEM",
        globs: ["*.p12", "*.pfx", "*.pem", "*.crt", "*.cer"] }
    ], win.dlgKeyCert !== "" ? win.dlgKeyCert : Paths.home + "/", false, function(chosen) {
      if (chosen !== "") {
        win.dlgKeyCert = chosen
        win.dlgKeySubject = ""
        win.dlgKeyError = ""
      }
    })
  }

  function pickSigningKey() {
    win._startPicker("Choose private key", [
      { name: "Private key files - PEM or DER",
        globs: ["*.pem", "*.key", "*.der"] }
    ], win.dlgKeyKey !== "" ? win.dlgKeyKey : Paths.home + "/", false, function(chosen) {
      if (chosen !== "") {
        win.dlgKeyKey = chosen
        win.dlgKeySubject = ""
        win.dlgKeyError = ""
      }
    })
  }

  function selectSavedSignature(index) {
    const lib = win._list(win.signatureLibrary)
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return
    const item = lib[i] ?? ({})
    win.dlgSavedIndex = i
    win.dlgSigKind = String(item.kind ?? "typed") === "drawn" ? "drawn" : "typed"
    win.dlgText = String(item.text ?? "")
    win.dlgStyle = String(item.style ?? "script")
    win.dlgColor = String(item.color ?? win.dlgColor)
    win.dlgStrokes = win._deepList(item.strokes)
    win.dlgSigAspect = Number(item.aspect) > 0.2 ? Number(item.aspect) : 3.0
    win.sigRev++
  }

  function removeSavedSignature(index) {
    const lib = win._list(win.signatureLibrary).slice()
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return
    lib.splice(i, 1)
    win.signatureLibrary = lib
    if (win.dlgSavedIndex === i) win.dlgSavedIndex = -1
    else if (win.dlgSavedIndex > i) win.dlgSavedIndex--
    win._persistPrefs()
    win.sigRev++
  }

  function openSignatureFromSettings(index) {
    openSignatureDialog(false, false)
    const i = Number(index)
    if (i >= 0) {
      selectSavedSignature(i)
    } else {
      win.dlgSavedIndex = -1
      win.dlgText = ""
      win.dlgStrokes = []
      win.sigRev++
    }
  }

  function signatureMatchesCurrent(item) {
    if (item === null || item === undefined) return false
    const kind = win.signatureKind === "drawn" ? "drawn" : "typed"
    const current = {
      kind: kind,
      text: kind === "typed" ? String(win.signatureText ?? "") : "",
      style: String(win.signatureStyle ?? "script"),
      color: String(win.signatureColor ?? "#1d1d1d"),
      strokes: kind === "drawn" ? win._deepList(win.signatureStrokes) : [],
      aspect: Number(win.signatureAspect) > 0.2 ? Number(win.signatureAspect) : 3.0
    }
    return _signatureFingerprint(current) === _signatureFingerprint(item)
  }

  function useSavedSignature(index) {
    const lib = win._list(win.signatureLibrary)
    const i = Number(index)
    if (!(i >= 0 && i < lib.length)) return false
    const item = lib[i] ?? ({})
    const kind = String(item.kind ?? "typed") === "drawn" ? "drawn" : "typed"
    win.signatureKind = kind
    if (kind === "drawn") {
      win.signatureStrokes = win._deepList(item.strokes)
      win.signatureAspect = Number(item.aspect) > 0.2 ? Number(item.aspect) : 3.0
    } else {
      win.signatureText = String(item.text ?? "")
    }
    win.signatureStyle = String(item.style ?? "script")
    win.signatureColor = String(item.color ?? "#1d1d1d")
    win._persistPrefs()
    win.sigRev++
    win.notify("Signature selected")
    return true
  }

  function sigUndoStroke() {
    const strokes = win._deepList(win.dlgStrokes)
    if (strokes.length === 0) return
    win.dlgStrokes = strokes.slice(0, strokes.length - 1)
    win.dlgSavedIndex = -1
    win.sigRev++
  }

  function sigStrokeStart(u, v) {
    const strokes = win._deepList(win.dlgStrokes)
    const next = strokes.slice()
    next.push([[Utils.clamp(Number(u) || 0, 0, 1), Utils.clamp(Number(v) || 0, 0, 1)]])
    win.dlgStrokes = next
    win.dlgSavedIndex = -1
    win.sigRev++
  }

  function sigStrokeMove(u, v) {
    const strokes = win._deepList(win.dlgStrokes)
    if (strokes.length === 0) return
    const lastStroke = win._list(strokes[strokes.length - 1])
    if (lastStroke.length === 0) return
    const last = win._list(lastStroke[lastStroke.length - 1])
    const uu = Utils.clamp(Number(u) || 0, 0, 1)
    const vv = Utils.clamp(Number(v) || 0, 0, 1)
    if (Math.hypot(uu - Number(last[0]), vv - Number(last[1])) < 0.004) return
    const next = strokes.slice()
    const stroke = lastStroke.slice()
    stroke.push([uu, vv])
    next[next.length - 1] = stroke
    win.dlgStrokes = next
    win.sigRev++
  }

  function clearSignatureDraft() {
    win.dlgStrokes = []
    win.dlgSavedIndex = -1
    win.sigRev++
  }

  function _placeSignature(page, cx, cy) {
    if (win.signatureKind === "drawn") return _placeDrawnSignature(page, cx, cy)
    if (win.signatureKind === "key") return _placeKeySignature(page, cx, cy, 0, 0)
    return _placeTypedSignature(page, cx, cy)
  }

  function _placeKeySignature(page, cx, cy, customW, customH) {
    if (!win.hasDoc || win.signatureKind !== "key" || !win.signatureKeyValid) return false
    const size = win._overlaySize(page)
    const w = Number(customW) > 0 ? Number(customW)
      : Math.min(210, Math.max(130, size.w * 0.4))
    const h = Number(customH) > 0 ? Number(customH) : Math.max(42, w * 0.34)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addDigitalSignature(page, x, y, w, h,
      String(win.signatureCertPath), String(win.signatureKeyPath),
      String(win.signatureKeyPassword), String(win.signatureKeyReason),
      String(win.signatureKeyLocation))
    if (res?.ok === true) {
      if (win.tool !== "select") win._applyTool("select", true)
      win.selectedAnnot = null
      win._markPageEdited(page)
      win._refreshAfterPageMutation(page)
      win.notify("Digital signature added. Save to finalize it.")
      return true
    }
    win.notifyError("Could not add digital signature",
      String(res?.error ?? "Unknown error"))
    return false
  }

  function _placeTypedSignature(page, cx, cy) {
    if (!win.hasDoc || String(win.signatureText).trim() === "") return false
    const size = win._overlaySize(page)
    const w = Math.min(210, Math.max(110, size.w * 0.4))
    const h = Math.max(36, w * 0.34)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const res = vbDocumentViewer.addTypedSignature(page, x, y, w, h, String(win.signatureText),
      String(win.signatureStyle), String(win.signatureColor))
    if (res?.ok === true) {
      if (win.tool !== "select") win._applyTool("select", true)
      win._pendingSelect = { page: page, index: Number(res.index) || 0 }
      win.selectedAnnot = null
      win._markPageEdited(page)
      win._refreshAfterPageMutation(page)
      win.notify("Signature placed")
      return true
    }
    win.notifyError("Could not place signature", String(res?.error ?? "Unknown error"))
    return false
  }

  function _placeDrawnSignature(page, cx, cy) {
    if (!win.hasDoc) return false
    const strokesSrc = win._deepList(win.signatureStrokes)
    if (!_hasStroke(strokesSrc)) return false
    const size = win._overlaySize(page)
    const aspect = Math.max(1.2, Math.min(6, Number(win.signatureAspect) || 3.0))
    const w = Math.min(230, Math.max(120, size.w * 0.42))
    const h = Math.max(32, w / aspect)
    const x = Utils.clamp(cx - w / 2, 0, Math.max(0, size.w - w))
    const y = Utils.clamp(cy - h / 2, 0, Math.max(0, size.h - h))
    const out = []
    for (let i = 0; i < strokesSrc.length; i++) {
      const src = win._list(strokesSrc[i])
      if (src.length < 2) continue
      const dst = []
      for (let j = 0; j < src.length; j++) {
        const pt = win._list(src[j])
        const u = Utils.clamp(Number(pt[0]) || 0, 0, 1)
        const v = Utils.clamp(Number(pt[1]) || 0, 0, 1)
        dst.push([x + u * w, y + v * h])
      }
      out.push(dst)
    }
    if (out.length === 0) return false
    const res = vbDocumentViewer.addSignatureInk(page, out, String(win.signatureColor), 1.8, 0.95)
    if (res?.ok === true) {
      if (win.tool !== "select") win._applyTool("select", true)
      win._pendingSelect = { page: page, index: Number(res.index) || 0 }
      win.selectedAnnot = null
      win._markPageEdited(page)
      win._refreshAfterPageMutation(page)
      win.notify("Signature placed")
      return true
    }
    win.notifyError("Could not place signature", String(res?.error ?? "Unknown error"))
    return false
  }

  function commitSignatureDialog() {
    if (!win.signatureDraftReady) return
    const kind = win.dlgSigKind === "drawn" ? "drawn"
      : (win.dlgSigKind === "key" ? "key" : "typed")
    const widgetRef = win.pendingSignatureWidget
    const placeRef = win._sigPlace
    if (kind === "key") {
      const cert = String(win.dlgKeyCert ?? "").trim()
      const key = String(win.dlgKeyKey ?? "").trim()
      const pass = String(win.dlgKeyPassword ?? "")
      if (!win.signingSupported) {
        win.dlgKeyError = "Key signing needs OpenSSL support in this build."
        return
      }
      if (cert === "") {
        win.dlgKeyError = "Choose a certificate file."
        return
      }
      win.dlgKeyError = ""
      const check = vbDocumentViewer.validateSigningKey(cert, key, pass)
      if (check?.ok !== true) {
        win.dlgKeyError = String(check?.error ?? "Could not unlock the signing key.")
        return
      }
      win.signatureKind = "key"
      win.signatureCertPath = cert
      win.signatureKeyPath = key
      win.signatureKeyPassword = pass
      win.signatureKeyReason = String(win.dlgKeyReason ?? "").trim()
      win.signatureKeyLocation = String(win.dlgKeyLocation ?? "").trim()
      win.signatureKeySubject = String(check.subject ?? "")
      win.signatureKeyValid = true
      win._persistPrefs()
      win.cancelDialog()
      if (widgetRef !== null && widgetRef !== undefined) {
        const wPage = Number(widgetRef.page) || 0
        const ov = win.pageOverlays[wPage]
        let cx = win._overlaySize(wPage).w / 2
        let cy = win._overlaySize(wPage).h / 2
        let ww = 0, hh = 0
        if (ov && win._isList(ov.widgets) && Number(widgetRef.index) >= 0
            && Number(widgetRef.index) < ov.widgets.length) {
          const r = ov.widgets[Number(widgetRef.index)].rect
          if (win._isList(r) && r.length >= 4) {
            cx = (Number(r[0]) + Number(r[2])) / 2
            cy = (Number(r[1]) + Number(r[3])) / 2
            ww = Number(r[2]) - Number(r[0])
            hh = Number(r[3]) - Number(r[1])
          }
        }
        _placeKeySignature(wPage, cx, cy, ww, hh)
      } else if (placeRef !== null && placeRef !== undefined) {
        _placeKeySignature(Number(placeRef.page) || 0,
          Number(placeRef.x) || 0, Number(placeRef.y) || 0, 0, 0)
      }
      return
    }
    const text = String(win.dlgText ?? "").trim()
    const strokes = win._deepList(win.dlgStrokes)
    if (kind === "typed" && text === "") return
    if (kind === "drawn" && !_hasStroke(strokes)) return
    const widget = win.pendingSignatureWidget
    const place = win._sigPlace
    win.signatureKind = kind
    if (kind === "typed") {
      win.signatureText = text
    } else {
      win.signatureStrokes = strokes
      win.signatureAspect = Number(win.dlgSigAspect) > 0.2 ? Number(win.dlgSigAspect) : 3.0
    }
    win.signatureStyle = String(win.dlgStyle ?? "script")
    win.signatureColor = String(win.dlgColor ?? "#1d1d1d")
    const item = {
      kind: kind,
      text: kind === "typed" ? win.signatureText : "",
      style: win.signatureStyle,
      color: win.signatureColor,
      strokes: kind === "drawn" ? win._deepList(win.signatureStrokes) : [],
      aspect: win.signatureAspect
    }
    const lib = win._list(win.signatureLibrary).slice()
    const editAt = Number(win.dlgSavedIndex)
    if (editAt >= 0 && editAt < lib.length) {
      lib[editAt] = item
    } else {
      const fp = _signatureFingerprint(item)
      let at = -1
      for (let i = 0; i < lib.length; i++) {
        if (_signatureFingerprint(lib[i]) === fp) { at = i; break }
      }
      if (at >= 0) lib.splice(at, 1)
      lib.unshift(item)
      if (lib.length > 12) lib.length = 12
    }
    win.signatureLibrary = lib
    win._persistPrefs()
    win.cancelDialog()
    if (widget !== null && widget !== undefined) {
      const wPage = Number(widget.page) || 0
      if (kind === "typed") {
        const res = vbDocumentViewer.setWidgetValue(wPage, Number(widget.index) || 0, text)
        if (res?.ok === true) {
          win._refreshAfterPageMutation(wPage)
          win.notify("Signature field filled")
        } else {
          win.notifyError("Could not fill signature field",
            String(res?.error ?? "Unknown error"))
        }
      } else {
        const ov = win.pageOverlays[wPage]
        let cx = win._overlaySize(wPage).w / 2
        let cy = win._overlaySize(wPage).h / 2
        if (ov && win._isList(ov.widgets) && Number(widget.index) >= 0
            && Number(widget.index) < ov.widgets.length) {
          const r = ov.widgets[Number(widget.index)].rect
          if (win._isList(r) && r.length >= 4) {
            cx = (Number(r[0]) + Number(r[2])) / 2
            cy = (Number(r[1]) + Number(r[3])) / 2
          }
        }
        _placeDrawnSignature(wPage, cx, cy)
      }
      return
    }
    if (place !== null && place !== undefined)
      _placeSignature(Number(place.page) || 0, Number(place.x) || 0, Number(place.y) || 0)
  }
}
