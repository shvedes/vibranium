#!/bin/bash
# QS toggle-to-published latency harness:
# through the vibranium CLI write path, measured by CommitProbe.qml.
#
# phase (i) resident daemon present: the CLI writer connects to the
# daemon socket for every toggle
# phase (ii) cold: no daemon, every toggle is a one-shot writer
#
# 100 sequential toggles per phase. Each sample is Date.now at toggle
# issue to the manifest-gated publication adopting the new revision,
# inside the probe (##LAT## lines). Percentiles are nearest-rank over
# the sorted samples. Pass: p95 <= 100 ms in both phases. On a fail this
# script only reports - the socket branch is a design
# decision, not something this harness implements.
#
# Usage: run-latency.sh [path-to-vibranium] [toggle-count]
# Env overrides: LATENCY_WORKDIR (default: a fresh mktemp dir; set it to
# a scratch path under /tmp/opencode for a kept, inspectable run),
# PROBE_KEY (default shell.wallpaper.enabled).
#
# Everything runs in a private config/state/runtime dir and a private
# D-Bus session: the real user daemon, socket and settings are never
# touched. Only PIDs this script spawned (daemon, private bus) are killed.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
PROBE="$SCRIPT_DIR/CommitProbe.qml"

BIN="${1:-${VIBRANIUM_BIN:-}}"
COUNT="${2:-100}"
KEY="${PROBE_KEY:-shell.wallpaper.enabled}"

if [[ -z "$BIN" ]]; then
  for _cand in "$REPO_ROOT/src/services/vibranium/build/bin/vibranium" \
    "$(command -v vibranium 2> /dev/null || true)"; do
    if [[ -n "$_cand" && -x "$_cand" ]]; then
      BIN="$_cand"
      break
    fi
  done
fi
if [[ -z "$BIN" || ! -x "$BIN" ]]; then
  printf 'run-latency: vibranium binary not found (pass its path as $1)\n' >&2
  exit 2
fi
if ! command -v qs > /dev/null 2>&1; then
  printf 'run-latency: qs not on PATH\n' >&2
  exit 2
fi
if ! command -v timeout > /dev/null 2>&1; then
  printf 'run-latency: timeout not on PATH\n' >&2
  exit 2
fi

WORK="${LATENCY_WORKDIR:-$(mktemp -d "${TMPDIR:-/tmp}/vb-gd9.XXXXXX")}"
mkdir -p "$WORK/config/vibranium" "$WORK/state" "$WORK/run" "$WORK/run/vibranium"
printf '{}\n' > "$WORK/config/vibranium/settings.json"

export XDG_CONFIG_HOME="$WORK/config"
export XDG_RUNTIME_DIR="$WORK/run"
export VIBRANIUM_RUNTIME="$WORK/run/vibranium"
export VIBRANIUM_STATE="$WORK/state"
export VIBRANIUM="${VIBRANIUM:-$REPO_ROOT}"
export QT_QPA_PLATFORM=offscreen

DAEMON_PID=""
DBUS_PID=""

cleanup() {
  if [[ -n "$DAEMON_PID" ]]; then
    kill "$DAEMON_PID" 2> /dev/null || true
    wait "$DAEMON_PID" 2> /dev/null || true
  fi
  if [[ -n "$DBUS_PID" ]]; then
    kill "$DBUS_PID" 2> /dev/null || true
    wait "$DBUS_PID" 2> /dev/null || true
  fi
}
trap cleanup EXIT

# A private session bus, so the resident daemon can own its bus name
# without touching the user's session.
if command -v dbus-daemon > /dev/null 2>&1; then
  _bus_out="$(dbus-daemon --session --fork --print-address --print-pid 2> /dev/null || true)"
  DBUS_SESSION_BUS_ADDRESS="$(printf '%s\n' "$_bus_out" | sed -n '1p')"
  DBUS_PID="$(printf '%s\n' "$_bus_out" | sed -n '2p')"
  export DBUS_SESSION_BUS_ADDRESS
fi

# Seed one publication so the probe's first adoption has a revision to
# toggle from. env ensure is the shell-free path; a cold toggle is the
# fallback if it does not publish on its own.
"$BIN" env ensure < /dev/null > "$WORK/ensure.log" 2>&1 || true
if [[ ! -f "$WORK/run/vibranium/pub/manifest.json" ]]; then
  printf '{"expectedRevision":0,"ops":[{"op":"toggle","key":"%s"}]}\n' "$KEY" \
    | "$BIN" settings transact > "$WORK/seed.log" 2>&1 || true
fi
if [[ ! -f "$WORK/run/vibranium/pub/manifest.json" ]]; then
  printf 'run-latency: daemon published no manifest; see %s/ensure.log and %s/seed.log\n' "$WORK" "$WORK" >&2
  exit 2
fi

# Percentiles over the sorted samples; prints "<p50> <p95>".
percentiles() {
  sort -n "$1" | awk '
    { a[NR] = $1 }
    END {
      if (NR == 0) { print "-1 -1"; exit }
      i50 = int(NR * 0.50 + 0.999); if (i50 < 1) i50 = 1
      i95 = int(NR * 0.95 + 0.999); if (i95 > NR) i95 = NR
      printf "%d %d", a[i50], a[i95]
    }'
}

OVERALL=0

run_phase() {
  local name="$1"
  local out="$WORK/$name.log" lat="$WORK/$name.lat"
  printf 'run-latency: phase %s (%s toggles, log %s)\n' "$name" "$COUNT" "$out"
  PROBE_COUNT="$COUNT" PROBE_KEY="$KEY" VIBRANIUM_BIN="$BIN" \
    timeout 300 qs --no-color -p "$PROBE" > "$out" 2>&1 || true
  # qs prefixes console records (" DEBUG qml: ##LAT## 28"), so extract
  # the field after the ##LAT## token wherever it sits on the line.
  awk '{ for (i = 1; i < NF; i++) if ($i == "##LAT##") { print $(i + 1); break } }' \
    "$out" > "$lat" 2> /dev/null || true
  local n
  n="$(wc -l < "$lat" 2> /dev/null || printf '0')"
  if [[ "$n" -eq 0 ]]; then
    printf 'run-latency: phase %s: NO SAMPLES (probe log follows)\n' "$name" >&2
    sed -n '1,40p' "$out" >&2
    OVERALL=1
    return
  fi
  local p50 p95 verdict
  read -r p50 p95 < <(percentiles "$lat")
  if [[ "$p95" -le 100 ]]; then
    verdict="PASS (p95 <= 100 ms)"
  else
    verdict="FAIL (p95 > 100 ms)"
    OVERALL=1
  fi
  printf 'run-latency: phase %s: n=%s p50=%sms p95=%sms %s\n' "$name" "$n" "$p50" "$p95" "$verdict"
  if [[ "$n" -lt "$COUNT" ]]; then
    printf 'run-latency: phase %s: only %s of %s toggles published\n' "$name" "$n" "$COUNT" >&2
    OVERALL=1
  fi
  if grep -q '##ERR##' "$out"; then
    grep '##ERR##' "$out" >&2
    OVERALL=1
  fi
}

# Phase (i): resident daemon.
"$BIN" --daemon > "$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!
_sock="$WORK/run/vibranium/vibranium.sock"
for _ in $(seq 1 100); do
  [[ -S "$_sock" ]] && break
  kill -0 "$DAEMON_PID" 2> /dev/null || break
  sleep 0.1
done
if [[ -S "$_sock" ]]; then
  run_phase resident
else
  printf 'run-latency: phase resident: daemon socket never appeared (log follows)\n' >&2
  sed -n '1,40p' "$WORK/daemon.log" >&2
  OVERALL=1
fi
kill "$DAEMON_PID" 2> /dev/null || true
wait "$DAEMON_PID" 2> /dev/null || true
DAEMON_PID=""
rm -f "$_sock"

# Phase (ii): cold one-shot writer per toggle.
run_phase cold

printf 'run-latency: workdir %s\n' "$WORK"
if [[ "$OVERALL" -eq 0 ]]; then
  printf 'run-latency: PASS (p95 <= 100 ms in both phases)\n'
else
  printf 'run-latency: FAIL - see per-phase p95 above\n'
fi
exit "$OVERALL"
