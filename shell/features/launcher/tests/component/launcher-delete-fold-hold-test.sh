#!/bin/bash
# Thin compatibility wrapper for policy-plane suite fixture runner.
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
export VB_LEGACY_SUITE_DIR="$VB_REPO_ROOT/tests/shell/suites/qml"
export VB_LEGACY_SUITE_FILE="$VB_REPO_ROOT/tests/shell/suites/qml/launcher-delete-fold-hold-test.sh"
exec bash "$VB_REPO_ROOT/tools/checks/policy/legacy-suites/qml/launcher-delete-fold-hold.sh" "$@"
