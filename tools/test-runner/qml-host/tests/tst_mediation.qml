// Host mediation probe: VbFileView paths outside VB_QML_ALLOW_ROOTS are
// clamped and reported through ##KV## mediation.fileview.denied.
import QtQml
import QtTest
import Vibranium.Host 1.0

TestCase {
  id: root

  when: false
  name: "mediation"

  VbFileView {
    id: view
    path: ""
    printErrors: false
  }

  function test_01_fileview_outside_root_is_clamped() {
    const outside = "/etc/passwd"
    view.path = outside
    verify(view.path === "", "disallowed VbFileView path was cleared, got: " + view.path)
    verify(view.blockLoading === true, "disallowed VbFileView loading blocked")
    verify(view.blockWrites === true, "disallowed VbFileView writes blocked")
    console.log("##KV## mediation.case=clamped")
  }

  function test_02_fileview_inside_root_is_allowed() {
    const inside = vbQmlStageRoot + "/Vibranium/Common/Context/qmldir"
    view.path = inside
    verify(view.path === inside, "allowed VbFileView path kept")
    console.log("##KV## mediation.case=allowed")
  }

  function test_03_xhr_outside_root_is_denied() {
    const xhr = new XMLHttpRequest()
    let status = -1
    xhr.open("GET", "file:///etc/passwd", false)
    xhr.send()
    status = xhr.status
    verify(status === 0, "disallowed file: XHR denied (status=" + status + ")")
    console.log("##KV## mediation.xhr=denied")
  }
}
