#!/bin/bash
# Benchmark the offscreen File Manager against a temporary synthetic directory.

set -uo pipefail

BENCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$BENCH_DIR/../lib/lib.sh"
source "$BENCH_DIR/../lib/qmlprobe.sh"

usage() {
  printf '%s\n' 'Usage: file-manager-perf.sh [details|icons|list]' \
    'SORT=modified tests a non-name sort. FM_PERF_FILES=19499 tests a complete listing.' \
    'The default fixture has 20,000 files and 500 directories.'
}

view="${1:-details}"
case "$view" in
  details|icons|list) ;;
  --help|-h) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
files="${FM_PERF_FILES:-20000}"
if [[ ! $files =~ ^[1-9][0-9]*$ ]]; then
  usage >&2
  exit 2
fi

scratch="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-perf.XXXXXX")" || exit 1
trap_add 'rm -rf -- "$scratch"'
mkdir -p "$scratch/fixture" "$scratch/state" "$scratch/runtime" || exit 1
chmod 700 "$scratch/runtime" || exit 1
python3 - "$scratch/fixture" "$files" <<'PY' || exit 1
import os
from pathlib import Path
import random
import sys

fixture = Path(sys.argv[1])
rng = random.Random(0)
for i in range(500):
    (fixture / f"dir-{i + 1:04}").mkdir()
for i in range(int(sys.argv[2])):
    (fixture / f"file-{i + 1:06}.txt").touch()
for entry in sorted(fixture.iterdir()):
    timestamp = rng.randint(10**9, 17 * 10**8)
    os.utime(entry, (timestamp, timestamp))
PY

export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/src/apps/file-manager/build/bin/vb-app-file-manager}"
export VIBRANIUM_STATE="$scratch/state" XDG_RUNTIME_DIR="$scratch/runtime"
export VB_FM_BIG_DIR="$scratch/fixture"
export VB_FM_BIG_COUNT="$(( files + 500 > 20000 ? 20000 : files + 500 ))"
export VB_FM_VIEW="$view" VB_FM_SORT="${SORT:-name}"

trap_add qp_teardown
if ! qp_run "$BENCH_DIR/file-manager-perf.qml" 120; then
  echo "The File Manager probe did not finish." >&2
  qp_out >&2
  exit 1
fi

sed -n 's/.*##KV## //p' < <(qp_out)
