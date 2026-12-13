#!/bin/bash
# Suite-facing adapter to the runner's native artifact manager.
#
# `native_build <src> <dest> [input...]` copies the prepared artifact
# for <src>'s component into <dest> (a private, writable copy), so
# suites that need a mutable build tree keep working without ever
# compiling independently or consuming a developer-built binary.
# Preparation itself is owned by runner/artifacts.py (production
# `make fingerprint`/`BUILD_DIR` rules, flock serialisation, atomic
# publication); this file contains no build policy of its own.
#
# Under the runner, VB_TEST_ARTIFACT_<COMPONENT> is set by the
# artifact plan and the copy is taken from there. Run standalone
# (outside the runner), the artifact is prepared through the same
# manager into the shared test cache — same identity, same publication
# rules — so there is still exactly one compilation/cache mechanism.

# _native_artifact_for <src-dir> - prints the prepared entry path.
_native_artifact_for() {
  local src="$1" name upper
  name="$(basename "$src")"
  upper="$(printf '%s' "$name" | tr 'a-z-' 'A-Z_')"
  # Indirect expansion via the VB_TEST_ARTIFACT_ namespace:
  if [[ -n ${VB_TEST_RUN_ID:-} ]]; then
    local var="VB_TEST_ARTIFACT_${upper}"
    printf '%s' "${!var:-}"
    return 0
  fi
  # Standalone: prepare through the artifact manager (reuse mode).
  local runner_dir root key_json
  runner_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  root="${SHELL_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/vb-shell-build-cache}"
  mkdir -p "$root" 2>/dev/null || return 1
  key_json="$(VB_TEST_ARTIFACT_CACHE="$root" PYTHONPATH="$runner_dir" \
    python3 -m runner.artifacts "$src" --cache "$root" --jobs "${NATIVE_BUILD_JOBS:-2}" 2>/dev/null)" || return 1
  printf '%s' "$key_json" | sed -nE 's/.*"entry": "([^"]+)".*/\1/p'
}

NATIVE_BUILD_JOBS="${NATIVE_BUILD_JOBS:-2}"

# native_build <source-dir> <build-dir> [ignored input dirs...]
#
# The extra input directories the old helper folded into its private
# fingerprint are covered by the production fingerprint (shared
# libraries are in COMPONENT_SOURCE_PATHS), so they are accepted for
# caller compatibility and otherwise unused. Returns nonzero when no
# valid prepared artifact can be provided.
native_build() {
  local src="$1" dest="$2"
  local entry
  entry="$(_native_artifact_for "$src")" || return 1
  if [[ -z $entry || ! -d "$entry/bin" ]]; then
    printf 'native_build: no prepared artifact for %s\n' "$src" >&2
    return 1
  fi
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  cp -a "$entry" "$dest" 2>/dev/null || return 1
  # The copy is the caller's private mutable tree (published entries
  # are read-only).
  chmod -R u+w "$dest" 2>/dev/null || true
  [[ -d "$dest/bin" ]]
}
