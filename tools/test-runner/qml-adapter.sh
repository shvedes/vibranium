#!/bin/bash
# Adapter contract for `qml-component` behavior targets (proposal-v5 §4.1).
#
# Preserves the qmlprobe structural TSV/KV transport so existing
# `tests/shell/lib/qmlprobe.sh` consumers (qp_run / qp_get / qp_assert)
# parse the output unchanged:
#
#   ##KV## <key>=<value>   observation (key: nonempty, no whitespace or '=')
#   ##PASS## <case>        one passed case
#   ##FAIL## <case>        one failed case
#   ##ERROR## <message>    host/contract error
#   ##DONE##               exactly one, last
#
# Output lines are emitted verbatim from vb-qml-host; debug/warning lines
# carry the qmlprobe-compatible " [A-Z]+ qml: " prefix. The adapter adds
# structural completion validation, exact case-set accounting and a
# `<output>.meta` completion record when --meta is supplied.
#
# Usage:
#   qml-adapter.sh --host <vb-qml-host> --target <tst_*.qml> [options]
#   qml-adapter.sh --list --target <tst_*.qml> [--host <vb-qml-host>]
#
# Options:
#   --list                  static case discovery, no product QML executed
#   --host <path>           host binary (default: VB_QML_HOST_BIN or
#                           tools/test-runner/qml-host/build/bin/vb-qml-host)
#   --target <path>         QML TestCase document (when: false)
#   --expect <csv>          explicit expected case names (else --list)
#   --timeout <seconds>     wall-clock deadline (default 60)
#   --case-timeout <ms>     per-case deadline (default 15000)
#   --allow-root <dir>      extra allowed fixture/data root (repeatable)
#   --warn-allow <text>     allowlisted QML warning substring (repeatable)
#   --context-json <json>   JSON object of extra context properties
#   --meta <path>           write qmlprobe-style completion metadata here
#   --out <path>            also write raw output here
#
# Environment:
#   VB_QML_HOST_BIN         host binary override
#   VB_QML_IMPORT_PATH      staged runtime bundle import path(s)
#   VB_QML_ALLOW_ROOTS      colon-separated fixture/data/runtime roots
#   VB_QML_WARN_ALLOW       colon-separated QML warning allowlist substrings
#   VB_QML_CONTEXT_JSON     extra context property JSON object
#   VB_TEST_BUNDLE          canonical test bundle root, added to allow roots
#   VB_TEST_TMPDIR          private scratch root for state/import mirror

set -u

_usage() {
  cat >&2 <<'EOF'
usage: qml-adapter.sh --target <tst_*.qml> [--host <bin>] [--list]
                      [--expect <csv>] [--timeout <s>] [--case-timeout <ms>]
                      [--allow-root <dir>]... [--warn-allow <text>]...
                      [--context-json <json>] [--meta <path>] [--out <path>]
EOF
}

HOST=""
TARGET=""
LIST=0
EXPECT=""
TIMEOUT=60
CASE_TIMEOUT=15000
ALLOW_ROOTS=()
WARN_ALLOW=()
CONTEXT_JSON=""
META=""
OUT=""

while (($#)); do
  case "$1" in
    --list) LIST=1; shift ;;
    --host) HOST="${2:-}"; shift 2 ;;
    --target) TARGET="${2:-}"; shift 2 ;;
    --expect) EXPECT="${2:-}"; shift 2 ;;
    --timeout) TIMEOUT="${2:-}"; shift 2 ;;
    --case-timeout) CASE_TIMEOUT="${2:-}"; shift 2 ;;
    --allow-root) ALLOW_ROOTS+=("${2:-}"); shift 2 ;;
    --warn-allow) WARN_ALLOW+=("${2:-}"); shift 2 ;;
    --context-json) CONTEXT_JSON="${2:-}"; shift 2 ;;
    --meta) META="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    -h|--help) _usage; exit 0 ;;
    *) printf 'qml-adapter: unknown argument: %s\n' "$1" >&2; _usage; exit 2 ;;
  esac
done

if [[ -z $TARGET ]]; then
  _usage
  exit 2
fi
if [[ ! -f $TARGET ]]; then
  printf '##ERROR## target QML not found: %s\n##DONE##\n' "$TARGET"
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z $HOST ]]; then
  HOST="${VB_QML_HOST_BIN:-$SCRIPT_DIR/qml-host/build/bin/vb-qml-host}"
fi
if [[ ! -x $HOST ]]; then
  printf '##ERROR## qml host binary not executable: %s (run make -C %s/qml-host)\n##DONE##\n' \
    "$HOST" "$SCRIPT_DIR" >&2
  exit 2
fi

# Private scratch: state files and the default import mirror never touch
# the real home or checkout state.
SCRATCH="$(mktemp -d "${VB_TEST_TMPDIR:-${TMPDIR:-/tmp}}/vb-qml-adapter.XXXXXX")"
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

export QT_QPA_PLATFORM=offscreen
export VB_HOST_NO_JOURNAL=1
export VB_QML_STATE_DIR="$SCRATCH/state"
export VB_QML_STAGE_ROOT="$VB_QML_STATE_DIR/import-root"
mkdir -p "$VB_QML_STATE_DIR"

# Allowlist is constructed from declared roots only; never the whole
# checkout. The host always adds its private state dir and target dir.
roots=()
add_root() {
  local r="$1"
  [[ -n $r && -d $r ]] || return 0
  local canonical
  canonical="$(cd "$r" && pwd -P)"
  case ":${roots[*]+${roots[*]}}:" in
    *":$r:"*) ;;
    *) roots+=("$r") ;;
  esac
  [[ $canonical == "$r" ]] || case ":${roots[*]+${roots[*]}}:" in
    *":$canonical:"*) ;;
    *) roots+=("$canonical") ;;
  esac
}
add_root_list() {
  local IFS=:
  local r
  for r in $1; do add_root "$r"; done
}
if [[ -n ${VB_QML_ALLOW_ROOTS:-} ]]; then add_root_list "$VB_QML_ALLOW_ROOTS"; fi
add_root "$VB_QML_STATE_DIR"
if [[ -n ${VB_QML_IMPORT_PATH:-} ]]; then add_root_list "$VB_QML_IMPORT_PATH"; fi
if [[ -n ${VB_TEST_BUNDLE:-} ]]; then add_root "$VB_TEST_BUNDLE"; fi
for r in "${ALLOW_ROOTS[@]}"; do add_root "$r"; done
export VB_QML_ALLOW_ROOTS="${roots[*]+$(IFS=:; echo "${roots[*]}")}"

if ((${#WARN_ALLOW[@]})); then
  VB_QML_WARN_ALLOW="$(IFS=:; echo "${WARN_ALLOW[*]}")"
  export VB_QML_WARN_ALLOW
fi
if [[ -n $CONTEXT_JSON ]]; then
  export VB_QML_CONTEXT_JSON="$CONTEXT_JSON"
fi

run_host() {
  local rc=0
  timeout --signal=TERM --kill-after=3 "${TIMEOUT}s" \
    "$HOST" "$@" >"$SCRATCH/raw" 2>&1 || rc=$?
  return "$rc"
}

emit_raw() {
  if [[ -n $OUT ]]; then cp "$SCRATCH/raw" "$OUT"; fi
  cat "$SCRATCH/raw"
}

# Structural validation uses the same rules as tests/shell/lib/qmlprobe.sh
# (strip optional " [A-Z]+ qml: " prefix and trailing CR, then check
# exactly one DONE, no ERROR, no malformed KV, no KV after DONE).
validate_stream() {
  awk '
    BEGIN {
      tab = sprintf("%c", 9)
      ws = " " tab sprintf("%c", 11) sprintf("%c", 12) sprintf("%c", 13)
      kv_re = "^##KV## [^" ws "=]+="
    }
    {
      rec = $0
      sub(/\r$/, "", rec)
      if (rec ~ /^ [A-Z]+ qml: /) sub(/^ [A-Z]+ qml: /, "", rec)
      if (rec == "##DONE##") { done++; if (!first_done) first_done = NR; next }
      if (rec ~ /^##ERROR##($| )/) { err++; next }
      if (substr(rec, 1, 6) == "##KV##") {
        if (rec ~ kv_re) {
          kv++
          if (first_done && NR > first_done) after++
          if (substr(rec, 8, 5) == "case=") {
            c = substr(rec, 13)
            ++seen[c]
            if (order[c] == 0) { order[c] = ++ncase; cases[ncase] = c }
          }
          if (substr(rec, 1, 13) == "##KV## cases=") declared = substr(rec, 14)
        } else malformed++
      } else if (substr(rec, 1, 8) == "##PASS##") {
        pass[substr(rec, 10)]++
      } else if (substr(rec, 1, 8) == "##FAIL##") {
        fail[substr(rec, 10)]++
      }
    }
    END {
      printf "done=%d kv=%d err=%d malformed=%d after=%d cases=%d declared=%d\n", \
        done + 0, kv + 0, err + 0, malformed + 0, after + 0, ncase + 0, declared + 0
      for (i = 1; i <= ncase; i++) {
        c = cases[i]
        printf "case=%s seen=%d pass=%d fail=%d\n", c, seen[c] + 0, pass[c] + 0, fail[c] + 0
      }
    }
  ' "$SCRATCH/raw"
}

write_meta() {
  local outcome="$1" state="$2"
  [[ -n $META ]] || return 0
  {
    printf 'state=%s\n' "$state"
    printf 'outcome=%s\n' "$outcome"
    printf 'target=%s\n' "$TARGET"
    printf 'host=%s\n' "$HOST"
    printf 'done_count=%s\n' "$DONE_COUNT"
    printf 'kv_count=%s\n' "$KV_COUNT"
    printf 'error_count=%s\n' "$ERR_COUNT"
    printf 'malformed_kv=%s\n' "$MALFORMED_COUNT"
    printf 'kv_after_done=%s\n' "$AFTER_COUNT"
    printf 'case_count=%s\n' "$CASE_COUNT"
    printf 'valid=%s\n' "$([[ $outcome == ok ]] && echo true || echo false)"
  } >"$META"
}

if ((LIST)); then
  run_host --list "$TARGET"
  rc=$?
  emit_raw
  exit "$rc"
fi

# Build the expected case set: --expect wins, else static --list on host.
expected=""
if [[ -n $EXPECT ]]; then
  expected="$EXPECT"
else
  run_host --list "$TARGET" >/dev/null
  expected="$(awk '
    /^ [A-Z]+ qml: / { sub(/^ [A-Z]+ qml: /, "") }
    /^##KV## case=/ { c = substr($0, 13); if (!seen[c]++) printf "%s%s", (n++ ? "," : ""), c }
  ' "$SCRATCH/raw")"
fi

run_host --timeout-ms "$CASE_TIMEOUT" --expect "$expected" "$TARGET"
host_rc=$?

stats="$(validate_stream)"
eval "$(printf '%s\n' "$stats" | awk '
  NR == 1 {
    for (i = 1; i <= NF; i++) {
      split($i, kv, "=")
      print "VALID_" toupper(kv[1]) "=" kv[2]
    }
  }
')"
DONE_COUNT="${VALID_DONE:-0}"
KV_COUNT="${VALID_KV:-0}"
ERR_COUNT="${VALID_ERR:-0}"
MALFORMED_COUNT="${VALID_MALFORMED:-0}"
AFTER_COUNT="${VALID_AFTER:-0}"
CASE_COUNT="${VALID_CASES:-0}"
DECLARED_COUNT="${VALID_DECLARED:-0}"

# Expected-case accounting: exact names, no duplicates, no missing, no extras.
case_error=0
while IFS= read -r row; do
  [[ -z $row ]] && continue
  IFS=' ' read -r name seen pass fail <<<"$row"
  name="${name#case=}"
  seen="${seen#seen=}"
  pass="${pass#pass=}"
  fail="${fail#fail=}"
  if ((seen != 1)); then case_error=1; fi
  if ((pass + fail != 1)); then case_error=1; fi
done < <(printf '%s\n' "$stats" | tail -n +2)

expected_count=0
if [[ -n $expected ]]; then
  expected_count="$(printf '%s' "$expected" | tr ',' '\n' | grep -c . || true)"
fi

outcome="ok"
state="finished"
if ((DONE_COUNT != 1 || ERR_COUNT > 0 || MALFORMED_COUNT > 0 || AFTER_COUNT > 0)); then
  outcome="malformed"; state="finished"; case_error=1
fi
if ((CASE_COUNT != expected_count || DECLARED_COUNT != expected_count)); then
  outcome="case-mismatch"; state="finished"; case_error=1
fi
if ((case_error != 0 || host_rc != 0)) && [[ $outcome == ok ]]; then
  outcome="failed"; state="finished"
fi

emit_raw
write_meta "$outcome" "$state"
[[ $outcome == ok ]] && exit 0
exit 1
