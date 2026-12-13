#!/bin/bash
# Thin compatibility launcher for the Vibranium shell test runner.
#
# All orchestration lives in the Python package under runner/
# (catalog validation, planning, scheduling, per-target supervision,
# isolation, native artifact preparation, authoritative results).
# This file only locates the checkout and execs it, so existing
# invocations keep working unchanged:
#
#   bash tests/shell/run-all.sh                 headless profile
#   bash tests/shell/run-all.sh --ui            all profile (compositor BLOCKed)
#   bash tests/shell/run-all.sh --list          catalog listing (no execution)
#   bash tests/shell/run-all.sh --only menu,unitgate -v
#   bash tests/shell/run-all.sh --jobs 8
#   bash tests/shell/run-all.sh --baseline      expected-failure registry
#
# See tests/shell/ARCHITECTURE.md for the CLI and exit-status contract.
set -uo pipefail

RUNNER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHONPATH="$RUNNER_DIR${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONPATH
# No bytecode in the checkout: the runner's own imports must not race
# a concurrent target's fresh-checkout integrity digest (the isolated
# per-target environments set this too; -B covers the runner itself).
export PYTHONDONTWRITEBYTECODE=1
exec python3 -B -m runner.cli "$@"
