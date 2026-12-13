#!/bin/bash
# Assertion harness for the shell test suites.
#
# Contract every suite follows:
#
#   source lib/harness.sh
#   t_init "suite-name"          # or: t_init "name" "description"
#   t_section "group"
#   t_eq "label" expected actual
#   t_summary
#
# t_summary is what decides the suite's exit status:
#
#   0   every assertion passed
#   1   at least one assertion failed
#   77  BLOCKED - the suite could not run here (missing tool, failed
#       platform gate). Never used to report a failure.
#
# The runner in run-all.sh reads the machine-readable result file to tell a
# genuine regression from a recorded pre-existing failure, so suites must
# only ever reach assertions through the t_* functions.

# Result file, set by run-all.sh. Format is TSV: status, section, label,
# detail. A suite that runs standalone gets a private file, and owns removing
# it: the runner sets SHELL_TEST_RESULTS so it can read the file after the
# suite exits, and a suite that deleted it would take the runner's copy with
# it. A standalone suite that leaks one file per run is a slow way to fill
# /tmp, so the private case is cleaned up on exit.
if [[ -n ${SHELL_TEST_RESULTS:-} ]]; then
  _T_RESULTS="$SHELL_TEST_RESULTS"
  _T_OWNS_RESULTS=0
else
  _T_RESULTS="$(mktemp "${TMPDIR:-/tmp}/vb-shell-results.XXXXXX")"
  export SHELL_TEST_RESULTS="$_T_RESULTS"
  _T_OWNS_RESULTS=1
  # trap_add, not trap: a suite installs its own EXIT cleanup (temp fixtures,
  # a probe mirror) and a plain trap would replace this one, leaving a file in
  # /tmp on every standalone run.
  trap_add "rm -f '$_T_RESULTS'"
fi

T_NAME="unnamed"
T_DESC=""
T_PASS=0
T_FAIL=0
T_TOTAL=0
T_SECTION=""
_T_INIT_DONE=0

# Failure detail is free text and can be the whole of a source file: a
# "must contain" assertion against a 650 KB QML file carries that file in its
# detail. Escaping such a detail with ${detail//...} costs time super-linear in
# its length (bash rescans the growing string), which turned one failing
# assertion in the File Manager contract suite into a multi-minute stall. A
# diagnostic is only useful up to a screenful anyway, so both the console and
# the results file get a bounded head: at most 20 lines and 4 KiB, with the
# omitted line count stated. Escaping then costs the same for every failure.
_T_DETAIL_LINES=20
_T_DETAIL_BYTES=4096

# _t_detail_head <text> - echo the bounded head of a failure detail.
_t_detail_head() {
  local text="$1" line out="" n=0 bytes=0
  local -a all
  mapfile -t all <<<"$text"
  local total=${#all[@]}
  for line in "${all[@]}"; do
    ((n >= _T_DETAIL_LINES)) && break
    ((bytes + ${#line} + 1 > _T_DETAIL_BYTES)) && break
    out+="$line"$'\n'
    bytes=$((bytes + ${#line} + 1))
    n=$((n + 1))
  done
  if ((total > n)); then
    out+="... ($((total - n)) more line(s) omitted)"
  else
    out="${out%$'\n'}"
  fi
  printf '%s' "$out"
}

# Color, dropped when stdout is not a terminal so CI logs stay readable.
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  _C_G=$'\e[0;32m'; _C_R=$'\e[0;31m'; _C_C=$'\e[0;36m'
  _C_Y=$'\e[0;33m'; _C_Z=$'\e[0;90m'; _C_B=$'\e[1m'; _C_0=$'\e[0m'
else
  _C_G=""; _C_R=""; _C_C=""; _C_Y=""; _C_Z=""; _C_B=""; _C_0=""
fi

# t_init <name> [description]
t_init() {
  T_NAME="$1"
  T_DESC="${2:-}"
  _T_INIT_DONE=1
  printf '%s%s%s' "$_C_B" "$T_NAME" "$_C_0"
  if [[ -n $T_DESC ]]; then
    printf ' %s- %s%s' "$_C_Z" "$T_DESC" "$_C_0"
  fi
  printf '\n'
}

t_section() {
  T_SECTION="$1"
  printf '\n%s--- %s ---%s\n' "$_C_C" "$1" "$_C_0"
}

_t_record() {
  local status="$1" label="$2" detail="${3:-}"
  # The detail is free text and routinely spans two lines ("expect: ...
  # got: ..."). Written raw, that second line becomes a second TSV row with
  # one field, and a detail line could even forge a PASS row for
  # run-all.sh's classifier. Escape the two characters the format cannot
  # carry, so one assertion is always exactly one row. Bound first: the
  # escape is linear in the detail but the detail can be a whole source file.
  detail="$(_t_detail_head "$detail")"
  detail="${detail//$'\n'/\\n}"
  detail="${detail//$'\r'/\\r}"
  detail="${detail//$'\t'/\\t}"
  # The label itself is free text too (multi-line NOTE texts are
  # labels): escape it and the section the same way, or one
  # assertion becomes several malformed rows (host-button, js/menu).
  # A carriage return counts: splitlines() treats it as a line break.
  label="${label//$'\n'/\\n}"
  label="${label//$'\r'/\\r}"
  label="${label//$'\t'/\\t}"
  local section_esc="${T_SECTION//$'\n'/\\n}"
  section_esc="${section_esc//$'\r'/\\r}"
  section_esc="${section_esc//$'\t'/\\t}"
  printf '%s\t%s\t%s\t%s\n' "$status" "$section_esc" "$label" "$detail" >>"$_T_RESULTS"
}

_t_ok() {
  T_PASS=$((T_PASS + 1))
  T_TOTAL=$((T_TOTAL + 1))
  _t_record PASS "$1" "${2:-}"
  printf '  %s[%02d]%s %sPASS%s %s\n' "$_C_Z" "$T_TOTAL" "$_C_0" "$_C_G" "$_C_0" "$1"
}

_t_no() {
  local label="$1" detail="${2:-}"
  T_FAIL=$((T_FAIL + 1))
  T_TOTAL=$((T_TOTAL + 1))
  detail="$(_t_detail_head "$detail")"
  _t_record FAIL "$label" "$detail"
  printf '  %s[%02d]%s %sFAIL%s %s\n' "$_C_Z" "$T_TOTAL" "$_C_0" "$_C_R" "$_C_0" "$label"
  if [[ -n $detail ]]; then
    local line
    while IFS= read -r line; do
      printf '        %s%s%s\n' "$_C_Z" "$line" "$_C_0"
    done <<<"$detail"
  fi
}

# t_skip <label> [reason] - records an explicitly unverified behavior. Kept
# separate from t_block so the runner can count real coverage gaps. A skip is
# never a pass.
t_skip() {
  printf '  %s[%02d]%s %sSKIP%s %s %s(%s)%s\n' \
    "$_C_Z" "$((T_TOTAL + 1))" "$_C_0" "$_C_Y" "$_C_0" "$1" "$_C_Z" "${2:-no reason given}" "$_C_0"
  _t_record SKIP "$1" "${2:-}"
  T_TOTAL=$((T_TOTAL + 1))
}

# t_note <text> - a recorded observation that is not an assertion. Used for
# something the suite checked and that a reader should know about - a
# documented difference from the shell README, a value that depends on the
# host. Notes are counted separately from the pass/fail total so they can
# never be mistaken for coverage.
T_NOTES=0
t_note() {
  T_NOTES=$((T_NOTES + 1))
  printf '  %snote%s %s\n' "$_C_Y" "$_C_0" "$1"
  _t_record NOTE "$1"
}

# t_block <reason> - the whole suite cannot run. Prints the reason and exits
# with the BLOCKED status so the runner classifies it as unrunnable rather
# than failed.
t_block() {
  printf '\n%sBLOCKED%s %s\n' "$_C_Y" "$_C_0" "$1"
  _t_record BLOCKED "$T_NAME" "$1"
  exit 77
}

# t_ok <label> [detail] - record an unconditional pass. For work already done
# where what is being asserted is that it did not throw.
#
# t_no <label> [detail] - record an unconditional failure. The mirror of t_ok,
# and the primitive every other helper is built from: t_eq and friends are all
# "t_no unless the condition held". A suite asserting a failure it already
# observed uses this.
t_ok() {
  _t_ok "$1" "${2:-}"
}

t_no() {
  _t_no "$1" "${2:-}"
}

# t_eq <label> <expected> <actual>
t_eq() {
  if [[ "$2" == "$3" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'expect: %s\ngot:    %s' "$2" "$3")"
  fi
}

# t_ne <label> <unexpected> <actual>
t_ne() {
  if [[ "$2" != "$3" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must not be: %s' "$2")"
  fi
}

# t_contains <label> <needle> <haystack>
t_contains() {
  if [[ "$3" == *"$2"* ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must contain: %s\ngot:           %s' "$2" "$3")"
  fi
}

# t_not_contains <label> <needle> <haystack>
t_not_contains() {
  if [[ "$3" != *"$2"* ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must not contain: %s\ngot:              %s' "$2" "$3")"
  fi
}

# t_match <label> <extended-regex> <actual> - regex match.
t_match() {
  if [[ "$3" =~ $2 ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must match: %s\ngot:        %s' "$2" "$3")"
  fi
}

# t_not_match <label> <extended-regex> <actual>
t_not_match() {
  if [[ ! "$3" =~ $2 ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must not match: %s\ngot:            %s' "$2" "$3")"
  fi
}

# t_true <label> <command...> - passes when the command exits 0.
t_true() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if ((rc == 0)); then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'command: %s\nexit:    %d\noutput:  %s' "$*" "$rc" "$out")"
  fi
}

# t_false <label> <command...> - passes when the command exits non-zero.
t_false() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if ((rc != 0)); then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'command: %s\nexit:    0 (expected non-zero)\noutput:  %s' "$*" "$out")"
  fi
}

# t_status <label> <expected-exit> <command...>
t_status() {
  local label="$1" want="$2"; shift 2
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if ((rc == want)); then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'command: %s\nexpect exit: %d\ngot exit:    %d\noutput:  %s' "$*" "$want" "$rc" "$out")"
  fi
}

# t_empty <label> <value>
t_empty() {
  if [[ -z "$2" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must be empty, got: %s' "$2")"
  fi
}

# t_not_empty <label> <value>
t_not_empty() {
  if [[ -n "$2" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "must not be empty"
  fi
}

# t_file <label> <path> - file exists and is readable.
t_file() {
  if [[ -f "$2" && -r "$2" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'not a readable file: %s' "$2")"
  fi
}

# t_no_file <label> <path>
t_no_file() {
  if [[ ! -e "$2" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must not exist: %s' "$2")"
  fi
}

# t_file_contains <label> <needle> <path>
#
# A fixed-string match against a file on disk, without loading the file into a
# shell variable first. `t_contains "$label" "$needle" "$(<"$path")"` reads
# the whole file for every assertion; on a 650 KB QML source repeated a hundred
# times that dominates the suite. grep reads it once per assertion from the
# page cache and never builds a shell string. A multi-line needle falls back to
# the in-memory form, because grep is line-oriented.
t_file_contains() {
  local label="$1" needle="$2" path="$3"
  if [[ $needle == *$'\n'* ]]; then
    t_contains "$label" "$needle" "$(<"$path")"
    return
  fi
  if grep -Fq -e "$needle" -- "$path" 2>/dev/null; then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'must contain: %s\nin: %s' "$needle" "$path")"
  fi
}

# t_file_not_contains <label> <needle> <path>
t_file_not_contains() {
  local label="$1" needle="$2" path="$3"
  if [[ $needle == *$'\n'* ]]; then
    t_not_contains "$label" "$needle" "$(<"$path")"
    return
  fi
  if grep -Fq -e "$needle" -- "$path" 2>/dev/null; then
    _t_no "$label" "$(printf 'must not contain: %s\nin: %s' "$needle" "$path")"
  else
    _t_ok "$label"
  fi
}

# t_file_match <label> <extended-regex> <path>
t_file_match() {
  if grep -Eq -e "$2" -- "$3" 2>/dev/null; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'must match: %s\nin: %s' "$2" "$3")"
  fi
}

# t_lines <label> <expected-count> <actual>
t_lines() {
  if [[ "$2" == "$3" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'expect %s line(s), got %s\nactual:\n%s' "$2" "$3" "$4")"
  fi
}

# t_sorted <label> <text> - the newline-separated text must already be in
# order. Used by the architecture suites, where a stable order is the
# property under test rather than a formatting detail.
t_sorted() {
  local label="$1" text="$2"
  local sorted
  sorted="$(printf '%s\n' "$text" | LC_ALL=C sort)"
  if [[ "$text" == "$sorted" ]]; then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'expect (sorted):\n%s\nactual:\n%s' "$sorted" "$text")"
  fi
}

# t_unique <label> <text> - no duplicate lines.
t_unique() {
  local label="$1" text="$2"
  local total uniq_count
  total="$(printf '%s\n' "$text" | LC_ALL=C sort | wc -l)"
  uniq_count="$(printf '%s\n' "$text" | LC_ALL=C sort -u | wc -l)"
  if [[ "$total" == "$uniq_count" ]]; then
    _t_ok "$label"
  else
    _t_no "$label" "$(printf 'duplicate lines in:\n%s' "$text")"
  fi
}

# t_count <label> <expected-count> <actual> - numeric equality where the
# values may be non-numeric strings such as "12 " or "+3".
t_count() {
  if [[ "$2" == "$3" ]]; then
    _t_ok "$1"
  else
    _t_no "$1" "$(printf 'expect count: %s, got: %s' "$2" "$3")"
  fi
}

t_summary() {
  local width=62
  printf '\n%s\n' "$(printf '=%.0s' $(seq 1 $width))"
  if ((T_FAIL == 0)); then
    printf '  %s%s passed%s' "$_C_G" "$T_PASS" "$_C_0"
  else
    printf '  %s%s passed%s  %s%s failed%s  %d total' \
      "$_C_G" "$T_PASS" "$_C_0" "$_C_R" "$T_FAIL" "$_C_0" "$T_TOTAL"
  fi
  if ((T_NOTES > 0)); then
    printf '  %s%d note%s%s' "$_C_Y" "$T_NOTES" "$_C_0" "$_C_0"
  fi
  printf '  %s(%s)%s\n' "$_C_Z" "$T_NAME" "$_C_0"
  printf '%s\n\n' "$(printf '=%.0s' $(seq 1 $width))"
  ((T_FAIL == 0))
}
