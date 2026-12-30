// Smoke TestCase for vb-qml-host: verifies case driving, KV/PASS/FAIL
// protocol, QtQuickTest::fail capture, and deterministic ordering.
import QtQml
import QtTest

TestCase {
  id: root

  when: false
  name: "smoke"

  property int counter: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function initTestCase() {
    kv("initTestCase", "called")
  }

  function init() {
    root.counter++
  }

  function cleanup() {}

  function cleanupTestCase() {
    kv("cleanupTestCase", "called")
  }

  function test_01_basic_compare() {
    compare(1 + 1, 2, "basic arithmetic")
    verify(root.counter >= 1)
    kv("smoke.counter", root.counter)
  }

  function test_02_qtquicktest_fail() {
    // Direct QtTest compare throws QtQuickTest::fail; the host must
    // catch it and report FAIL without aborting the remaining cases.
    compare(1, 2, "intentional mismatch for protocol test")
  }

  function test_03_after_failure() {
    verify(true, "subsequent cases still execute")
    kv("smoke.after", "ok")
  }
}
