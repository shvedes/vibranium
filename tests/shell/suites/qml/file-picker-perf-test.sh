#!/bin/bash
# Suite: file-picker-perf - end-to-end picker latency per directory size
# against the real native backend (headless Quickshell: ask->first rows
# and ask->settled from QML's clock), plus PSS of the Quickshell process
# and its vb-file-manager child while a large directory is held open,
# and confirmation that the backend child is gone after release.
# Thresholds are generous bounds against pathological regressions, not
# precise budgets; the printed ##KV## values are the measurements.

source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-picker-perf" "picker latency by directory size and held-open PSS"

require_qs
require_tools python3
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-perf.XXXXXX")"
STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-picker-perf-state.XXXXXX")"
trap_add 'rm -rf "$ROOT" "$STATE_DIR"; qp_teardown'

SIZES="${VB_PICKER_PERF_SIZES:-100 1000 10000 100000}"
python3 - "$ROOT" "$SIZES" <<'EOF'
import os, sys
root, sizes = sys.argv[1], sys.argv[2].split()
for size in sizes + ["10000"]:
    d = os.path.join(root, "d" + size)
    os.makedirs(d, exist_ok=True)
    for i in range(int(size)):
        p = os.path.join(d, f"f{i:06d}.txt")
        if not os.path.exists(p):
            with open(p, "w") as fh:
                fh.write("x\n")
EOF
export VB_PICKER_PERF_ROOT="$ROOT"
export VB_PICKER_PERF_SIZES="$SIZES"
export VIBRANIUM_STATE="$STATE_DIR"

cfg="$(qp_setup)"
cp "$TESTS_SHELL_DIR/suites/qml/probes/file-picker-perf.qml" "$cfg/__probe.qml"
OUT="$ROOT/out.txt"
setsid env QT_QPA_PLATFORM=offscreen VB_PICKER_PERF_ROOT="$ROOT" VB_PICKER_PERF_DEBUG="${VB_PICKER_PERF_DEBUG:-}" \
  VB_PICKER_PERF_SIZES="$SIZES" VIBRANIUM_STATE="$STATE_DIR" \
  VB_FILE_PICKER_PORTAL_SOCKET="$ROOT/portal-test.sock" \
  VIBRANIUM_FILE_MANAGER_BACKEND="$VIBRANIUM_FILE_MANAGER_BACKEND" \
  qs --no-color -p "$cfg/__probe.qml" > "$OUT" 2>&1 &
QSPID=$!

pss_of() {
  awk '/^Pss:/{print $2}' "/proc/$1/smaps_rollup" 2>/dev/null || echo ""
}
uss_of() {
  awk '/^Uss:/{print $2}' "/proc/$1/smaps_rollup" 2>/dev/null || echo "n/a"
}
rss_of() {
  awk '/^VmRSS:/{print $2}' "/proc/$1/status" 2>/dev/null || echo "n/a"
}
backend_child() {
  for c in $(pgrep -P "$1" 2>/dev/null); do
    if [[ "$(cat "/proc/$c/comm" 2>/dev/null)" == "vb-file-manager" ]]; then
      echo "$c"
      return
    fi
  done
}

# Wait for the hold phase, then sample while the picker is presented.
HOLD_PSS="" HOLD_USS="n/a" HOLD_RSS="n/a" FM_PSS="" FM_USS="n/a" FM_PID="" BASE_PSS=""
for _ in $(seq 1 900); do
  if [[ -z "$BASE_PSS" ]] && grep -q '##KV## constructed=' "$OUT" 2>/dev/null; then
    BASE_PSS="$(pss_of "$QSPID")"
  fi
  if grep -q 'holdReady=1' "$OUT" 2>/dev/null; then
    HOLD_PSS="$(pss_of "$QSPID")"
    HOLD_USS="$(uss_of "$QSPID")"
    HOLD_RSS="$(rss_of "$QSPID")"
    FM_PID="$(backend_child "$QSPID")"
    [[ -n "$FM_PID" ]] && FM_PSS="$(pss_of "$FM_PID")"
    [[ -n "$FM_PID" ]] && FM_USS="$(uss_of "$FM_PID")"
    break
  fi
  kill -0 "$QSPID" 2>/dev/null || break
  sleep 0.5
done

for _ in $(seq 1 200); do
  grep -q '##DONE##' "$OUT" 2>/dev/null && break
  sleep 0.2
done
for _ in $(seq 1 15); do
  RELEASED_CHILD="$(backend_child "$QSPID")"
  [[ -z "$RELEASED_CHILD" ]] && break
  sleep 0.2
done
kill -TERM -"$QSPID" 2>/dev/null
wait "$QSPID" 2>/dev/null

kv() { sed -n "s/.*##KV## $1=//p" "$OUT" | head -1; }
# Baseline quickshell PSS before the hold (sampled at first sight of the
# probe output, before the large directory opens).
lt() { [[ -n "$1" && -n "$2" && "$1" -lt "$2" ]]; }

if ! grep -q '##DONE##' "$OUT"; then
  t_no "the perf probe reached ##DONE##" "$(tail -30 "$OUT")"
else
  t_eq "the window constructs" "true" "$(kv constructed)"
  for size in $SIZES; do
    rows="$(kv "rows_$size")"
    expect="$size"; (( expect > 5000 )) && expect=5000
    t_eq "size $size lists its first page ($expect)" "$rows" "$expect"
    if lt "$(kv "first_$size")" 8000; then
      t_ok "size $size first rows at $(kv "first_$size")ms (<8000ms)"
    else
      t_no "size $size first rows fast enough" "first=$(kv "first_$size")ms"
    fi
    if lt "$(kv "visible_$size")" 8000 && [[ "$(kv "visible_$size")" -le "$(kv "first_$size")" ]]; then
      t_ok "size $size surface presentable at $(kv "visible_$size")ms (before first rows)"
    else
      t_no "size $size surface presents before first rows" "visible=$(kv "visible_$size")ms first=$(kv "first_$size")ms"
    fi
    if lt "$(kv "complete_$size")" 30000; then
      t_ok "size $size settled at $(kv "complete_$size")ms (<30000ms)"
    else
      t_no "size $size settled fast enough" "complete=$(kv "complete_$size")ms"
    fi
  done
  if [[ -n "$(kv filterComplete)" ]]; then
    if lt "$(kv filterComplete)" 8000; then
      t_ok "portal filter first page settled at $(kv filterComplete)ms (<8000ms), rows=$(kv filterRows)"
    else
      t_no "portal filter first page fast enough" "filterComplete=$(kv filterComplete)ms"
    fi
  fi
  if [[ -n "$HOLD_PSS" && -n "$FM_PSS" ]]; then
    t_ok "held-open PSS: quickshell=${HOLD_PSS}KiB (delta vs baseline ${BASE_PSS:-?}KiB, USS=${HOLD_USS}KiB RSS=${HOLD_RSS}KiB) vb-file-manager=${FM_PSS}KiB (USS=${FM_USS}KiB)"
  else
    t_no "held-open PSS sampled" "qs=${HOLD_PSS:-} fm=${FM_PSS:-}"
  fi
  if [[ -z "$RELEASED_CHILD" ]]; then
    t_ok "the backend child is released after the picker closes"
  else
    t_no "the backend child is released after the picker closes" "still running: $RELEASED_CHILD"
  fi
fi

[[ -n "${VB_PICKER_PERF_DEBUG:-}" ]] && cp "$OUT" /tmp/opencode/perf_out.txt 2>/dev/null
t_summary
