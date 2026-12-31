#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../../.. && pwd)"
  export VB_REPO_ROOT
fi
export VB_LEGACY_SUITE_DIR="$VB_REPO_ROOT/tests/shell/fixtures/js"
# Suite: js/daemon-parity - the shadow-mode proof. Seeded random
# settings transactions (set/toggle/reset/transact incl. invalid ops,
# idle and night-light groups) run through the real SettingsLib.js in
# node and through `vibranium --shadow` on scratch state; the
# would-be durable outputs must be byte-identical and the durable
# inputs must not move. The parity engine is daemon-parity.mjs
# alongside this wrapper.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"
source "$VB_REPO_ROOT/tests/shell/lib/nativebuild.sh"

t_init "daemon-parity" "shadow-mode settings parity against SettingsLib.js"

require_tools node python3

NATIVE="$VIBRANIUM_DIR/src/services/vibranium"

t_section "the prepared artifact"
if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
  BUILD_ROOT="${VB_TEST_ARTIFACT_VIBRANIUM:-}"
  if [[ -z $BUILD_ROOT || ! -d $BUILD_ROOT/bin ]]; then
    t_block "vibranium: declared vibranium artifact unset under runner"
  fi
  t_ok "the vibranium artifact is prepared" "$BUILD_ROOT"
else
  BUILD_ROOT="$VIBRANIUM_DIR/src/services/vibranium/build"
  if [[ ! -x $BUILD_ROOT/bin/vibranium ]]; then
    if native_build "$NATIVE" "$BUILD_ROOT" >/dev/null 2>&1; then
      t_ok "the vibranium artifact is prepared" "native_build"
    else
      t_no "the vibranium artifact is prepared" "native_build failed"
      t_summary
      exit 1
    fi
  else
    t_ok "the vibranium artifact is prepared" "in-tree build"
  fi
fi
BIN="$BUILD_ROOT/bin/vibranium"
t_file "the release executable is produced" "$BIN"

WORK="$(mktemp -d)"
trap_add 'rm -rf "$WORK"'

t_section "seeded shadow parity sequences"
if timeout 170 node "${VB_LEGACY_SUITE_DIR}/daemon-parity.mjs" --bin "$BIN" --work "$WORK" > "$WORK/parity.log" 2>&1; then
  t_ok "daemon shadow outputs byte-match the JS reference" "$(tail -1 "$WORK/parity.log")"
else
  t_no "daemon shadow outputs byte-match the JS reference" "$(tail -20 "$WORK/parity.log")"
fi

t_summary
