#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "recording-backend" "recording lifecycle with a fake encoder and real gsr-cli"
require_tools python3 gsr-cli jq flock timeout

t_true "start, stop, fallback and crash handling work over the private control socket" \
  python3 "$TESTS_SHELL_DIR/fixtures/cli/fixtures/recording-backend.py" "$VIBRANIUM_DIR"

t_summary
