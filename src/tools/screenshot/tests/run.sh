#!/usr/bin/env bash
# vb-core-screenshot component tests (unregistered; run manually after make).
#
# Covers: --help/-h/--version, the explicit --probe handshake, GNU usage
# errors (exit 2, "<name>: <detail>" plus the Try trailer on stderr),
# flag-combination validation, prefix matching and short bundling at the
# tool level, the bare interactive-selection default (pending lane: it
# needs a compositor/portal UI and may block or answer without one),
# --json (error path always; the success object only on a reachable
# capture lane), unsupported window capture on this host's portal
# (exit 2), --delay, out-of-bounds region validation (exit 3 when a
# capture lane is reachable), one non-interactive --all capture attempt,
# and clipboard delivery through Clipboard1.OfferAndSelect (the service
# owns the selection; the pasted PNG must match the saved file).
#
# Parser minutiae (bundling forms, "=value" rules, prefix ambiguity,
# operand placement) are pinned in src/lib/cli/tests; these cases cover
# the vb-core-screenshot mapping on top of the library.
#
# Capture cases write only under $VB_SCREENSHOT_SCRATCH and only read the
# session. The clipboard case replaces the session selection through the
# clipboard service.
set -u

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BIN=${VB_SCREENSHOT_BIN:-"$SCRIPT_DIR/../build/bin/vb-core-screenshot"}
SCRATCH_BASE=${VB_SCREENSHOT_SCRATCH:-/tmp/opencode/screenshot-skel}
SCRATCH="$SCRATCH_BASE/component-tests"

PASS=0
FAIL=0
SKIP=0

pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP %s (%s)\n' "$1" "$2"; }

if [[ ! -x "$BIN" ]]; then
    printf 'FAIL binary not found or not executable: %s\n' "$BIN"
    printf 'Run make in src/tools/screenshot first.\n'
    exit 1
fi

rm -rf -- "$SCRATCH"
mkdir -p "$SCRATCH/pictures" || exit 1
OUT="$SCRATCH/stdout.txt"
ERR="$SCRATCH/stderr.txt"
RC=0

run_bin() {
    timeout 30 "$BIN" "$@" >"$OUT" 2>"$ERR"
    RC=$?
}

one_error_line() {
    [[ $(wc -l <"$ERR") -eq 1 ]] && grep -q '^error: ' "$ERR"
}

# GNU usage-error shape: exit 2, empty stdout, first stderr line
# "vb-core-screenshot: <detail>", then the Try trailer. $1 = detail prefix.
is_usage_error() {
    [[ $RC -eq 2 ]] && [[ ! -s "$OUT" ]] \
        && grep -qF "vb-core-screenshot: $1" "$ERR" \
        && grep -qFx "Try 'vb-core-screenshot --help' for more information." "$ERR"
}

# --- help / version ---
run_bin --help
if [[ $RC -eq 0 ]] && grep -q '^Usage: vb-core-screenshot \[OPTIONS\]' "$OUT" \
    && grep -q '^Options:' "$OUT" && [[ ! -s "$ERR" ]]; then
    pass "help exit 0"
else
    fail "help (rc=$RC)"
fi

run_bin -h
if [[ $RC -eq 0 ]] && grep -q '^Usage:' "$OUT" && [[ ! -s "$ERR" ]]; then
    pass "short help exit 0"
else
    fail "short help (rc=$RC)"
fi

# Help is terminal in argv order: an earlier --help wins over later junk.
run_bin --help --bogus
if [[ $RC -eq 0 ]] && grep -q '^Usage:' "$OUT" && [[ ! -s "$ERR" ]]; then
    pass "help before junk exit 0"
else
    fail "help before junk (rc=$RC err=$(cat "$ERR"))"
fi

run_bin -V
if [[ $RC -eq 0 ]] && [[ $(cat "$OUT") == "vb-core-screenshot 1" ]] && [[ ! -s "$ERR" ]]; then
    pass "version -V exit 0"
else
    fail "version -V (rc=$RC out=$(cat "$OUT"))"
fi

run_bin --version
if [[ $RC -eq 0 ]] && [[ $(cat "$OUT") == "vb-core-screenshot 1" ]] && [[ ! -s "$ERR" ]]; then
    pass "version --version exit 0"
else
    fail "version --version (rc=$RC out=$(cat "$OUT"))"
fi

# --- explicit probe handshake (exact byte format) ---
run_bin --probe
if [[ $RC -eq 0 ]] && [[ $(cat "$OUT") == '{"event": "ready", "protocol": 1}' ]] \
    && [[ ! -s "$ERR" ]]; then
    pass "probe --probe ready protocol 1"
else
    fail "probe --probe ready (rc=$RC out=$(cat "$OUT"))"
fi

# --- probe is standalone ---
run_bin --probe --json
if is_usage_error "--probe takes no other arguments"; then
    pass "probe with other args usage exit 2"
else
    fail "probe with other args (rc=$RC err=$(cat "$ERR"))"
fi

# --- usage errors (exit 2, GNU shape) ---
run_bin --bogus
if is_usage_error "unrecognized option '--bogus'"; then
    pass "usage unknown long option exit 2"
else
    fail "usage unknown long option (rc=$RC err=$(cat "$ERR"))"
fi

run_bin -z
if is_usage_error "invalid option -- 'z'"; then
    pass "usage unknown short option exit 2"
else
    fail "usage unknown short option (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --output
if is_usage_error "option '--output' requires an argument"; then
    pass "usage missing argument exit 2"
else
    fail "usage missing argument (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --save=x
if is_usage_error "option '--save' doesn't allow an argument"; then
    pass "usage value on flag exit 2"
else
    fail "usage value on flag (rc=$RC err=$(cat "$ERR"))"
fi

# The old verb words are operands now, not commands.
run_bin output
if is_usage_error "unexpected operand 'output'"; then
    pass "usage old verb word operand exit 2"
else
    fail "usage old verb word (rc=$RC err=$(cat "$ERR"))"
fi

run_bin -- --all
if is_usage_error "unexpected operand '--all'"; then
    pass "usage terminator operand exit 2"
else
    fail "usage terminator (rc=$RC err=$(cat "$ERR"))"
fi

# Optional-argument values attach only with '=': the next word is an
# operand, never the region/window value.
run_bin --region 10x10+0+0
if is_usage_error "unexpected operand '10x10+0+0'"; then
    pass "usage region space value is operand exit 2"
else
    fail "usage region space value (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --window pick
if is_usage_error "unexpected operand 'pick'"; then
    pass "usage window space value is operand exit 2"
else
    fail "usage window space value (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --region=12x34
if is_usage_error "--region: region must have the form"; then
    pass "usage bad region syntax exit 2"
else
    fail "usage bad region syntax (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --window=bogus
if is_usage_error "--window must be 'active' or 'pick'"; then
    pass "usage bad window value exit 2"
else
    fail "usage bad window value (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --output eDP-1
if is_usage_error "--output cannot be combined with --all"; then
    pass "usage --all with --output exit 2"
else
    fail "usage --all with --output (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --window=active --region=10x10+0+0
if is_usage_error "--window cannot be combined with --region"; then
    pass "usage --window with --region exit 2"
else
    fail "usage --window with --region (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --save --no-save
if is_usage_error "--save and --no-save are mutually exclusive"; then
    pass "usage save/no-save conflict exit 2"
else
    fail "usage save/no-save conflict (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --no-save
if is_usage_error "--no-save requires --clipboard"; then
    pass "usage no-save without clipboard exit 2"
else
    fail "usage no-save without clipboard (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --delay abc
if is_usage_error "--delay must be a non-negative number of seconds"; then
    pass "usage bad delay exit 2"
else
    fail "usage bad delay (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --timeout 0
if is_usage_error "--timeout must be a positive number of seconds"; then
    pass "usage bad timeout exit 2"
else
    fail "usage bad timeout (rc=$RC err=$(cat "$ERR"))"
fi

# --- prefix matching and bundling reach runtime (exit 2 is runtime here,
# proven by the error:-line shape instead of the GNU shape) ---
run_bin --window --tim 15
if [[ $RC -eq 2 ]] && one_error_line && grep -q '^error: unsupported:' "$ERR"; then
    pass "unique prefix --tim parsed"
else
    fail "unique prefix --tim (rc=$RC err=$(cat "$ERR"))"
fi

run_bin --all --portal -ca
if [[ $RC -eq 2 ]] && one_error_line && grep -q '^error: unsupported:' "$ERR"; then
    pass "short bundle -ca parsed"
else
    fail "short bundle -ca (rc=$RC err=$(cat "$ERR"))"
fi

# --- portal cannot do all (no capture attempted) ---
run_bin --all --portal
if [[ $RC -eq 2 ]] && one_error_line && grep -q '^error: unsupported:' "$ERR"; then
    pass "all --portal unsupported exit 2"
else
    fail "all --portal (rc=$RC err=$(cat "$ERR"))"
fi

# --- --json errors are unchanged: one error line, empty stdout ---
run_bin --all --portal --json
if [[ $RC -eq 2 ]] && one_error_line && grep -q '^error: unsupported:' "$ERR" \
    && [[ ! -s "$OUT" ]]; then
    pass "json error unchanged exit 2 empty stdout"
else
    fail "json error (rc=$RC out=$(cat "$OUT") err=$(cat "$ERR"))"
fi

# --- removed hidden --clipboard-holder mode is now a usage error ---
run_bin --clipboard-holder
if is_usage_error "unrecognized option '--clipboard-holder'"; then
    pass "removed --clipboard-holder mode is a usage error"
else
    fail "removed --clipboard-holder (rc=$RC err=$(cat "$ERR"))"
fi

# --- window capture unsupported on this host's portal (v2) ---
run_bin --window --timeout 15
if [[ $RC -eq 2 ]] && one_error_line && grep -q '^error: unsupported:' "$ERR"; then
    pass "window unsupported exit 2"
else
    fail "window unsupported (rc=$RC err=$(cat "$ERR"))"
fi

# --- delay elapses before the (unsupported) window attempt ---
START_MS=$(date +%s%N)
run_bin --window --delay 2 --timeout 15
ELAPSED_MS=$(( ($(date +%s%N) - START_MS) / 1000000 ))
if [[ $RC -eq 2 && $ELAPSED_MS -ge 1900 ]]; then
    pass "delay 2 elapsed ${ELAPSED_MS}ms exit 2"
else
    fail "delay (rc=$RC elapsed=${ELAPSED_MS}ms err=$(cat "$ERR"))"
fi

export XDG_PICTURES_DIR="$SCRATCH/pictures"

# --- bare invocation: interactive selection default, NOT a usage error.
# Pending lane: whether it answers without UI depends on the portal;
# blocking until the outer test timeout is reported as a skip. ---
run_bin --timeout 5
BARE_SAVED=$(head -n 1 "$OUT" 2>/dev/null)
if [[ $RC -eq 0 && -n "$BARE_SAVED" && -f "$BARE_SAVED" ]]; then
    pass "bare interactive selection captured"
elif [[ $RC -eq 124 ]]; then
    skip "bare interactive selection" "blocked awaiting portal UI (pending lane)"
elif [[ $RC -ne 0 && ! -s "$OUT" ]] && ! grep -q "^Try 'vb-core-screenshot --help'" "$ERR"; then
    pass "bare interactive selection attempted (lane outcome rc=$RC)"
else
    fail "bare interactive (rc=$RC out=$(cat "$OUT") err=$(cat "$ERR"))"
fi

# --- out-of-bounds region: exit 3 when verification is reachable ---
run_bin --region=100000x100000+100000+100000 --timeout 20
if [[ $RC -eq 3 ]] && one_error_line; then
    pass "out-of-bounds region exit 3"
elif [[ $RC -eq 2 ]]; then
    skip "out-of-bounds region" "no direct/portal lane reachable: $(cat "$ERR")"
else
    fail "out-of-bounds region (rc=$RC err=$(cat "$ERR"))"
fi

# --- one non-interactive capture attempt (--all: every output, direct) ---
LANE_OK=0
run_bin --all --timeout 20
SAVED=""
if [[ $RC -eq 0 ]]; then
    SAVED=$(head -n 1 "$OUT")
    if [[ -n "$SAVED" && -f "$SAVED" ]] && python3 -c '
import sys
with open(sys.argv[1], "rb") as fh:
    sys.exit(0 if fh.read(8) == b"\x89PNG\r\n\x1a\n" else 1)
' "$SAVED"; then
        pass "all capture saved PNG"
        LANE_OK=1
    else
        fail "all capture exit 0 but no valid PNG (out=$(cat "$OUT"))"
    fi
else
    skip "all capture" "lane unreachable rc=$RC: $(cat "$ERR")"
fi

# --- --json success object (only with a working lane; no compositor-free
# success flag exists, so this shares the lane with the human capture) ---
if [[ $LANE_OK -eq 1 ]]; then
    run_bin --all --json --timeout 20
    if [[ $RC -eq 0 ]] && python3 -c '
import json, os, sys
with open(sys.argv[1], "rb") as fh:
    raw = fh.read()
obj = json.loads(raw)
paths = obj.get("paths") or []
ok = (
    raw.count(b"\n") == 1
    and obj.get("outcome") == "success"
    and obj.get("verb") == "all"
    and len(paths) >= 1
    and obj.get("clipboard") is False
    and obj.get("clipboard_holder_pid") is None
    and obj.get("annotated") is False
    and all(os.path.isfile(p) for p in paths)
)
if ok:
    for p in paths:
        with open(p, "rb") as fh:
            if fh.read(8) != b"\x89PNG\r\n\x1a\n":
                ok = False
                break
sys.exit(0 if ok else 1)
' "$OUT"; then
        pass "json success object"
    else
        fail "json success (rc=$RC out=$(cat "$OUT") err=$(cat "$ERR"))"
    fi
else
    skip "json success object" "capture lane unreachable"
fi

# --- clipboard delivery via Clipboard1.OfferAndSelect (working lane) ---
if [[ $LANE_OK -eq 1 ]]; then
    run_bin --all --save --clipboard --timeout 20
    CLIP_RC=$RC
    if [[ $CLIP_RC -ne 0 ]]; then
        fail "clipboard run (rc=$CLIP_RC err=$(cat "$ERR"))"
    elif ! grep -q '^clipboard-offer: ok$' "$OUT"; then
        fail "clipboard run reported no offer (out=$(cat "$OUT"))"
    else
        pass "clipboard via Clipboard1.OfferAndSelect"
        CLIP_SAVED=$(head -n 1 "$OUT")
        if command -v wl-paste >/dev/null 2>&1; then
            if timeout 15 wl-paste --type image/png >"$SCRATCH/paste.png" 2>/dev/null \
                && cmp -s "$CLIP_SAVED" "$SCRATCH/paste.png"; then
                pass "clipboard selection serves exact PNG after tool exits"
            else
                fail "clipboard paste mismatch"
            fi
        else
            skip "clipboard paste" "wl-paste not installed"
        fi
    fi
else
    skip "clipboard delivery" "capture lane unreachable"
fi

printf 'RESULT pass=%s fail=%s skip=%s scratch=%s\n' "$PASS" "$FAIL" "$SKIP" "$SCRATCH"
[[ $FAIL -eq 0 ]]
