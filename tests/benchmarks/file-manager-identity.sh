#!/bin/bash
# Reproducible frontend benchmark for selection identity preparation.
#
#   tests/benchmarks/file-manager-identity.sh
#
# Builds the File Manager window in a headless Quickshell, synthesizes a
# 10 000-row listing, and reports the cost of preparing a whole selection for a
# mutation. This is the path whose indexed lookup replaced a per-value scan of
# the pane, so a regression to the old shape is visible as seconds rather than
# milliseconds.
#
# The native backend latency harness is file-manager-listing.py; the two cover
# different halves of the pipeline and are not comparable.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../shell/lib/lib.sh"
source "$HERE/../shell/lib/qmlprobe.sh"

if ! command -v qs > /dev/null; then
  printf 'qs (Quickshell) is required\n' >&2
  exit 2
fi

export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
BENCH_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-identity.XXXXXX")"
trap 'rm -rf "$BENCH_DIR"' EXIT
export VIBRANIUM_STATE="$BENCH_DIR/state"
export VIBRANIUM_CACHE="$BENCH_DIR/cache"
export XDG_CONFIG_HOME="$BENCH_DIR/config"
mkdir -p "$VIBRANIUM_STATE" "$VIBRANIUM_CACHE" "$XDG_CONFIG_HOME"

if ! qp_run "$HERE/file-manager-identity.qml" 90; then
  printf 'the identity probe did not finish\n' >&2
  qp_out | tail -40 >&2
  exit 1
fi

qp_out | grep '##KV##' | sed 's/.*##KV## //'
