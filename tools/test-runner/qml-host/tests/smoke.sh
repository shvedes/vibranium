#!/bin/bash
# Runnable smoke test for the C++ QML component test host and adapter.
#
#   tests/smoke.sh [path-to-vb-qml-host]
#
# Checks: build/link prerequisites, --list, PASS/FAIL/KV + ##DONE##
# protocol, qmlprobe-compatible structural validation, expected-case
# enforcement, when:true rejection, warning gate, mediation, and
# offscreen construction of the four app window holders.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
HOST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ADAPTER="$ROOT/tools/test-runner/qml-adapter.sh"
HOST="${1:-$HOST_DIR/build/bin/vb-qml-host}"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-qml-host-smoke.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
# Never expose the caller's desktop/session state to host or adapter runs.
mkdir -p "$TMP/home" "$TMP/config" "$TMP/cache" "$TMP/state" "$TMP/data" "$TMP/run" "$TMP/tmp"
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/config" XDG_CACHE_HOME="$TMP/cache" \
  XDG_STATE_HOME="$TMP/state" XDG_DATA_HOME="$TMP/data" XDG_RUNTIME_DIR="$TMP/run" \
  TMPDIR="$TMP/tmp" VIBRANIUM="$ROOT" VIBRANIUM_STATE="$TMP/state/vibranium" \
  VIBRANIUM_CACHE="$TMP/cache/vibranium" VIBRANIUM_RUNTIME="$TMP/run/vibranium" \
  QT_QPA_PLATFORM=offscreen NO_COLOR=1
unset DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS WAYLAND_DISPLAY DISPLAY HYPRLAND_INSTANCE_SIGNATURE

fail=0
ok() { printf 'ok   - %s\n' "$1"; }
no() { printf 'FAIL - %s\n' "$1"; fail=1; }

if [[ ! -x $HOST ]]; then
  no "host binary exists ($HOST); run make -C $HOST_DIR"
  exit 1
fi
ok "host binary built"

# Structural validator identical to qmlprobe.sh's completion check.
check_structure() {
  awk '
    BEGIN { tab=sprintf("%c",9); ws=" " tab sprintf("%c",11) sprintf("%c",12) sprintf("%c",13); kv_re="^##KV## [^" ws "=]+=" }
    { rec=$0; sub(/\r$/,"",rec); if (rec ~ /^ [A-Z]+ qml: /) sub(/^ [A-Z]+ qml: /,"",rec)
      if (rec == "##DONE##") { done++; if (!first_done) first_done=NR; next }
      if (rec ~ /^##ERROR##($| )/) { err++; next }
      if (substr(rec,1,6)=="##KV##") {
        if (rec ~ kv_re) { kv++; if (first_done && NR>first_done) after++ }
        else malformed++
      }
    }
    END { exit ((done == 1 && err == 0 && malformed == 0 && after == 0) ? 0 : 1) }
  ' "$1"
}

# --list must not execute product QML (no ##PASS##/##FAIL## records).
"$HOST" --list "$HOST_DIR/tests/tst_smoke.qml" >"$TMP/list.out" 2>&1
if grep -q '^##KV## case=test_01_basic_compare$' "$TMP/list.out" \
   && grep -q '^##KV## cases=3$' "$TMP/list.out" \
   && grep -q '^##DONE##$' "$TMP/list.out" \
   && ! grep -q '^##PASS##' "$TMP/list.out"; then
  ok "--list discovers cases without executing product QML"
else
  no "--list discovers cases without executing product QML"
  cat "$TMP/list.out"
fi

# PASS/FAIL/KV + DONE on the intentional failure smoke TestCase.
"$HOST" "$HOST_DIR/tests/tst_smoke.qml" >"$TMP/smoke.out" 2>&1
smoke_rc=$?
if ((smoke_rc == 1)) \
   && grep -q '^##PASS## test_01_basic_compare$' "$TMP/smoke.out" \
   && grep -q '^##FAIL## test_02_qtquicktest_fail$' "$TMP/smoke.out" \
   && grep -q '^##PASS## test_03_after_failure$' "$TMP/smoke.out" \
   && grep -q '^##KV## fail.test_02_qtquicktest_fail=' "$TMP/smoke.out" \
   && check_structure "$TMP/smoke.out"; then
  ok "cases drive sequentially, QtQuickTest::fail caught, qmlprobe structure valid"
else
  no "cases drive sequentially, QtQuickTest::fail caught, qmlprobe structure valid (rc=$smoke_rc)"
  cat "$TMP/smoke.out"
fi

# Exact expected-case mismatch must fail visibly.
if "$HOST" --expect "test_01_basic_compare" "$HOST_DIR/tests/tst_smoke.qml" \
     >"$TMP/mismatch.out" 2>&1; then
  no "expected-case mismatch is rejected"
elif grep -q '^##ERROR## expected case set mismatch' "$TMP/mismatch.out" \
     && grep -q '^##DONE##$' "$TMP/mismatch.out"; then
  ok "expected-case mismatch is rejected"
else
  no "expected-case mismatch is rejected (bad diagnostics)"
fi

# when:true auto-run TestCase is forbidden.
cat >"$TMP/when-true.qml" <<'QML'
import QtQml
import QtTest
TestCase {
  when: true
  function test_auto() { verify(true) }
}
QML
if "$HOST" "$TMP/when-true.qml" >"$TMP/when-true.out" 2>&1; then
  no "when:true TestCase is rejected"
elif grep -q 'when:true is forbidden' "$TMP/when-true.out"; then
  ok "when:true TestCase is rejected"
else
  no "when:true TestCase is rejected (bad diagnostics)"
fi

# Warning gate: a component warning fails the case unless allowlisted.
cat >"$TMP/warn.qml" <<'QML'
import QtQml
import QtTest
TestCase {
  when: false
  function test_warn() {
    console.warn("deliberate warning")
    verify(true)
  }
}
QML
if "$HOST" "$TMP/warn.qml" >"$TMP/warn.out" 2>&1; then
  no "QML warning gate fails a warning-emitting case"
elif grep -q '^##FAIL## test_warn$' "$TMP/warn.out"; then
  ok "QML warning gate fails a warning-emitting case"
else
  no "QML warning gate fails a warning-emitting case (bad diagnostics)"
fi
if VB_QML_WARN_ALLOW="deliberate warning" "$HOST" "$TMP/warn.qml" \
     >"$TMP/warn-allowed.out" 2>&1; then
  ok "VB_QML_WARN_ALLOW allowlists a known warning"
else
  no "VB_QML_WARN_ALLOW allowlists a known warning"
  cat "$TMP/warn-allowed.out"
fi

# Adapter contract (pass + fail + meta + list).
"$ADAPTER" --list --target "$HOST_DIR/tests/tst_smoke.qml" >"$TMP/adapter-list.out" 2>&1
if grep -q '^##KV## cases=3$' "$TMP/adapter-list.out"; then
  ok "qml-adapter.sh --list"
else
  no "qml-adapter.sh --list"
fi
if "$ADAPTER" --target "$HOST_DIR/tests/tst_smoke.qml" \
     --meta "$TMP/smoke.meta" >"$TMP/adapter-fail.out" 2>&1; then
  no "qml-adapter.sh reports failing cases"
elif grep -q '^outcome=failed$' "$TMP/smoke.meta" \
     && check_structure "$TMP/adapter-fail.out"; then
  ok "qml-adapter.sh reports failing cases"
else
  no "qml-adapter.sh reports failing cases (bad meta)"
fi
if "$ADAPTER" --target "$HOST_DIR/tests/tst_mediation.qml" \
     --meta "$TMP/mediation.meta" >"$TMP/adapter-pass.out" 2>&1 \
     && grep -q '^outcome=ok$' "$TMP/mediation.meta"; then
  ok "qml-adapter.sh passes a clean TestCase"
else
  no "qml-adapter.sh passes a clean TestCase"
  cat "$TMP/adapter-pass.out"
fi

# Mediation: file: XHR and VbFileView outside allowed roots are denied.
if grep -q '^##KV## mediation.fileview.denied=/etc/passwd$' "$TMP/adapter-pass.out" \
   && grep -q '^##KV## mediation.xhr.denied=/etc/passwd$' "$TMP/adapter-pass.out"; then
  ok "file: XHR and VbFileView mediation deny checkout-external paths"
else
  no "file: XHR and VbFileView mediation deny checkout-external paths"
fi

# Offscreen constructibility of the four app window holders/facade.
if "$ADAPTER" --target "$HOST_DIR/tests/tst_app_construction.qml" \
     --warn-allow "overrides a member of the base object" \
     --meta "$TMP/construction.meta" >"$TMP/construction.out" 2>&1 \
     && grep -q '^outcome=ok$' "$TMP/construction.meta"; then
  ok "Text Editor, Media Player, Paint and File Manager construct offscreen with zero unexpected warnings"
else
  no "app construction offscreen"
  grep -E '^##FAIL|^##KV## fail|^QMLWARN' "$TMP/construction.out" | head -30
fi

if ((fail)); then
  printf '\nSMOKE FAILED\n'
  exit 1
fi
printf '\nSMOKE OK\n'
