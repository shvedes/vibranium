#!/bin/bash
# Reproducible frontend benchmark for streamed listing adoption.
#
#   tests/benchmarks/file-manager-listing-model.sh
#
# Feeds 10 000 synthetic entries through the File Manager window's real merge,
# sort, filter, identity-index and ListModel-diff path in backend-sized
# batches. It measures the QML half only; file-manager-listing.py measures
# native enumeration, JSON framing and IPC delivery.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../shell/lib/lib.sh"
source "$HERE/../shell/lib/qmlprobe.sh"

if ! command -v qs > /dev/null; then
  printf 'qs (Quickshell) is required\n' >&2
  exit 2
fi

export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
BENCH_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-listing-model.XXXXXX")"
trap 'rm -rf "$BENCH_DIR"' EXIT
export VIBRANIUM_STATE="$BENCH_DIR/state"
export VIBRANIUM_CACHE="$BENCH_DIR/cache"
export XDG_CONFIG_HOME="$BENCH_DIR/config"
mkdir -p "$VIBRANIUM_STATE" "$VIBRANIUM_CACHE" "$XDG_CONFIG_HOME"

if ! qp_run "$HERE/file-manager-listing-model.qml" 90; then
  printf 'the listing-model probe did not finish\n' >&2
  qp_out | tail -40 >&2
  exit 1
fi

qp_out | grep '##KV##' | sed 's/.*##KV## //'
