#!/bin/bash
# Suite: daemon-adoption - QS-side adoption smoke (L1s lane).
#
# Outer harness for tests/shell/fixtures/daemon/run-adoption.sh: the
# fixture seeds vibranium publications in a scratch runtime dir
# (daemon binary when available, hand-written files otherwise)
# and drives the real HyprlandSettings, MiscSettings, SystemFont,
# HiddenWallpapers and Wallpaper singletons offscreen through
# AdoptionProbe.qml. This wrapper owns only the verdict plumbing: one
# fixture run, its exit status, and the per-singleton adoption lines.
#
# NOT registered in tests/shell/catalog.toml yet (the coordinator
# registers it); run it directly with bash.

source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../../tests/shell/lib/harness.sh"

t_init "daemon-adoption" "QS singletons adopt daemon publications; torn reads rejected"

require_tools bash python3 timeout grep awk sed mktemp

FIXTURE="$TESTS_SHELL_DIR/fixtures/daemon/run-adoption.sh"
t_file "the adoption fixture runner exists" "$FIXTURE"
t_file "the adoption probe exists" "$TESTS_SHELL_DIR/fixtures/daemon/AdoptionProbe.qml"

mkdir -p /tmp/opencode
WORK="$(mktemp -d /tmp/opencode/vb-daemon-adoption.XXXXXX)"
cleanup() {
  chmod -R u+w "$WORK" 2> /dev/null || true
  rm -rf "$WORK"
}
trap_add cleanup

RUN_LOG="$WORK/run-adoption.log"
RUN_RC=0
bash "$FIXTURE" > "$RUN_LOG" 2>&1 || RUN_RC=$?

t_section "fixture run"
t_eq "run-adoption.sh exits 0" "0" "$RUN_RC"
if [[ $RUN_RC -ne 0 ]]; then
  t_note "fixture output follows"
  sed -n '1,80p' "$RUN_LOG"
fi

t_section "adoption verdicts"
for line in \
  "ok probe constructed all five singletons=true" \
  "ok hypr desired value adopted" \
  "ok misc effective cursor pair adopted" \
  "ok misc fonts list adopted" \
  "ok SystemFont saw the manifest=true" \
  "ok hidden list adopted" \
  "ok wallpaper current adopted=true" \
  "ok torn hypr publication rejected=true" \
  "ok torn misc publication rejected=true" \
  "ok torn wallpaper publication rejected=true" \
  "ok torn hidden list rejected=true" \
  "ok hypr observed binding" \
  "ok hypr stale observation rejected" \
  "PASS (all singletons adopted; torn rejected; observed binding verified)"
do
  t_file_contains "verdict: $line" "$line" "$RUN_LOG"
done

t_file_not_contains "no FAIL verdicts" "run-adoption: FAIL:" "$RUN_LOG"

t_summary
