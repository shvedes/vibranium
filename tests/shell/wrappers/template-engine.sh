#!/bin/bash
# Wrapper: run tests/template-engine.sh and translate its summary into
# the runner's TSV assertion transport. The template suite's own
# assertions (176 checks) run unchanged; this adapter only reports
# the outcome through the authoritative collector.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../../.." && pwd)"
TARGET="$REPO/tests/template-engine.sh"

out_file="$(mktemp "${TMPDIR:-/tmp}/vb-template-out.XXXXXX")"
trap 'rm -f "$out_file"' EXIT

rc=0
bash "$TARGET" >"$out_file" 2>&1 || rc=$?
cat "$out_file"

# The engine summary line, ANSI stripped: "  N passed  M failed  T total".
# Anchor both captures at the fields: a greedy leading .* would eat
# all but the last digit of N (176 read as 6).
summary="$(sed -e 's/\x1b\[[0-9;]*m//g' "$out_file" | grep -E '[0-9]+ passed' | tail -1 || true)"
passed="$(printf '%s' "$summary" | sed -nE 's/^[[:space:]]*([0-9]+)[[:space:]]+passed.*/\1/p')"
failed="$(printf '%s' "$summary" | sed -nE 's/^[[:space:]]*[0-9]+[[:space:]]+passed[[:space:]]+([0-9]+)[[:space:]]+failed.*/\1/p')"

if [[ -n ${SHELL_TEST_RESULTS:-} ]]; then
  # Structured internal accounting (see runner/collector.py): the
  # wrapped suite's own pass/fail totals go in the sidecar as
  # internal checks; this wrapper's single summary row is recorded
  # as a wrapper row so the collector never double-counts it. The
  # numbers come from the suite's summary line (its only machine
  # interface) but are validated here and carried structurally.
  [[ $passed =~ ^[0-9]+$ ]] || passed=0
  [[ $failed =~ ^[0-9]+$ ]] || failed=0
  if ((rc == 0)) && [[ -n $summary ]] && ((passed + failed > 0)) && ((failed == 0)); then
    printf 'PASS\t%s\t%s\t%s\n' "summary" "template engine suite" \
      "exit-contract wrapper: ${passed} passed, ${failed} failed, ${summary}" \
      >>"$SHELL_TEST_RESULTS"
    printf '{"checks": %s, "failed": %s, "kind": "template", "skipped": 0, "wrapper_failed_rows": 0, "wrapper_rows": 1}\n' \
      "$((passed + failed))" "$failed" >"${SHELL_TEST_RESULTS}.internal.json"
  else
    printf 'FAIL\t%s\t%s\t%s\n' "summary" "template engine suite" \
      "exit ${rc}: ${passed:-?} passed, ${failed:-?} failed" \
      >>"$SHELL_TEST_RESULTS"
    printf '{"checks": %s, "failed": %s, "kind": "template", "skipped": 0, "wrapper_failed_rows": 1, "wrapper_rows": 1}\n' \
      "$((passed + failed))" "$failed" >"${SHELL_TEST_RESULTS}.internal.json"
    # Fail closed: an absent/zero-check summary is a failure even if
    # the wrapped suite happened to exit 0 without reporting one.
    [[ $rc == 0 ]] && rc=1
  fi
fi
exit "$rc"
