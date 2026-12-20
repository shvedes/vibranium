#!/bin/bash
# Benchmark: frame cost while typing and scrolling a large document, with the
# tab indicators off and on. See text-editor-frames.qml for the measurement.
#
# bash tests/shell/bench/text-editor-frames.sh
#
# Not a suite: it lives outside suites/ so run-all.sh does not discover it.

set -uo pipefail

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$BENCH_DIR/../lib/lib.sh"
source "$BENCH_DIR/../lib/qmlprobe.sh"

if ! command -v qs >/dev/null 2>&1; then
  echo "qs is not installed" >&2
  exit 77
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/vb-text-editor-frames.XXXXXX")" || exit 1
cleanup() {
  qp_teardown
  rm -rf "$WORK"
}
trap_add cleanup
ISOLATION="$WORK/env"
mkdir -p "$ISOLATION/config" "$ISOLATION/state/vibranium" \
  "$ISOLATION/cache/vibranium" "$ISOLATION/data" "$ISOLATION/run" "$ISOLATION/run/vibranium"
export XDG_RUNTIME_DIR="$ISOLATION/run"
export XDG_CONFIG_HOME="$ISOLATION/config"
export XDG_STATE_HOME="$ISOLATION/state"
export XDG_CACHE_HOME="$ISOLATION/cache"
export XDG_DATA_HOME="$ISOLATION/data"
export VIBRANIUM="$ISOLATION/data"
export VIBRANIUM_STATE="$ISOLATION/state/vibranium"
export VIBRANIUM_CACHE="$ISOLATION/cache/vibranium"
export VIBRANIUM_RUNTIME="$ISOLATION/run/vibranium"

export TEXT_EDITOR_BENCH_FILE="$WORK/large.txt"
awk 'BEGIN { for (i = 1; i <= 16000; i++) printf "line %05d\tvalue\tmore text %d\n", i, i }' \
  >"$TEXT_EDITOR_BENCH_FILE"

if ! qp_run "$BENCH_DIR/text-editor-frames.qml" 180; then
  echo "the probe did not finish:" >&2
  qp_out >&2
  exit 1
fi

sed -n 's/.*##KV## /  /p' < <(qp_out)
