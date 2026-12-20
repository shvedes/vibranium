#!/usr/bin/env bash
# vb-cli unit tests. Builds the parser test binary from the library
# sources and runs it. Scratch output lives under /tmp/opencode/cli-lib
# unless CLI_LIB_SCRATCH overrides it.
set -eu

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LIB_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
WORK=${CLI_LIB_SCRATCH:-/tmp/opencode/cli-lib}/tests
CXX=${CXX:-clang++}
if [[ "${CXX}" == "g++" ]]; then
    CXX=clang++
fi
VB_CXX_STD=${VB_CXX_STD:-c++23}

mkdir -p "$WORK"
"$CXX" -O2 -g -std="$VB_CXX_STD" -Wall -Wextra -Wpedantic \
    -I"$LIB_DIR/include" \
    "$LIB_DIR/src/cli.cpp" "$SCRIPT_DIR/cli_tests.cpp" \
    -o "$WORK/cli-tests"
"$CXX" -O2 -g -std="$VB_CXX_STD" -Wall -Wextra -Wpedantic -pthread \
    -I"$LIB_DIR/include" \
    "$LIB_DIR/src/shellclient.cpp" "$SCRIPT_DIR/shellclient_tests.cpp" \
    -o "$WORK/shellclient-tests"
"$WORK/cli-tests"
"$WORK/shellclient-tests"
