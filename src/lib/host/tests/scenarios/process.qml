import QtQml
import QtQuick
import Vibranium.Host 1.0

Item {
  id: root
  function emit(k, v) { console.log("KV " + k + "=" + v) }
  property int collWaitChanges: 0
  property int collFastChanges: 0
  property var lines: []
  property string catOut: ""

  // Step 1: collectors. waitForEnd=true on stdout (SplitParser is
  // on stderr here), waitForEnd=false collector on stderr.
  VbProcess {
    id: p1
    command: ["/bin/sh", "-c", "printf 'e1\\n'; sleep 0.25; printf 'e2' >&2; sleep 0.25; printf 'e3\\n' >&2; printf 'o1\\n'; sleep 0.25; printf 'o2'"]
    stdout: VbStdioCollector {
      id: collWait
      waitForEnd: true
      onDataChanged: root.collWaitChanges++
    }
    stderr: VbStdioCollector {
      id: collFast
      waitForEnd: false
      onDataChanged: root.collFastChanges++
    }
    onExited: (code, status) => {
      emit("p1_exited", code + "/" + status)
      emit("p1_wait_text", JSON.stringify(collWait.text))
      emit("p1_wait_changes", String(root.collWaitChanges))
      emit("p1_fast_text", JSON.stringify(collFast.text))
      emit("p1_fast_changes", String(root.collFastChanges))
      p2.running = true
    }
  }

  // Step 2: split parser lines + trailing partial.
  VbProcess {
    id: p2
    command: ["/bin/sh", "-c", "printf 'a\\n'; sleep 0.2; printf 'b\\npartial'; sleep 0.2; printf 'c\\n'; sleep 0.2; printf 'tail-no-newline'"]
    stdout: VbSplitParser {
      onRead: (line) => root.lines.push(String(line))
    }
    onExited: (code, status) => {
      emit("p2_lines", JSON.stringify(root.lines))
      p3.running = true
    }
  }

  // Step 3: stdin write + disable (EOF), cat echoes.
  VbProcess {
    id: p3
    command: ["/bin/sh", "-c", "cat"]
    stdinEnabled: true
    stdout: VbStdioCollector {
      id: collCat
      waitForEnd: false
      onDataChanged: root.catOut = collCat.text
    }
    onStarted: {
      p3.write("hello-stdin\n")
      p3.stdinEnabled = false
    }
    onExited: (code, status) => {
      emit("p3_exited", code + "/" + status)
      emit("p3_cat_text", JSON.stringify(root.catOut))
      p4.running = true
    }
  }

  // Step 4: crash.
  VbProcess {
    id: p4
    command: ["/bin/sh", "-c", "kill -SEGV $$"]
    onCrashed: (code) => emit("p4_crashed", String(code))
    onExited: (code, status) => {
      emit("p4_exited", code + "/" + status)
      emit("DONE", "process")
      Qt.quit()
    }
  }

  Timer {
    interval: 100
    running: true
    onTriggered: p1.running = true
  }
}
