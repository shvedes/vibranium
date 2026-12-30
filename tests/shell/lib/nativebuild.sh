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
# The component's module.toml supplies the declared builder, outputs
# and targets, so a CMake artifact is prepared from CMakeLists rather
# than silently falling back to the retained Makefile.

# _native_prepare_entry <src> <cache> [legacy-app]
# Prints the prepared entry path (or nothing on failure).
_native_prepare_entry() {
  local src="$1" cache="$2" variant="${3:-}" runner_dir
  runner_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  VB_TEST_ARTIFACT_CACHE="$cache" PYTHONPATH="$runner_dir" \
    NATIVE_BUILD_JOBS="$NATIVE_BUILD_JOBS" \
    python3 - "$src" "$cache" "$variant" <<'PY'
import os
import sys
import tomllib

from runner import artifacts

src, cache, variant = sys.argv[1:4]
build = {}
manifest = os.path.join(src, "module.toml")
try:
    with open(manifest, "rb") as fh:
        build = tomllib.load(fh).get("build") or {}
except (OSError, tomllib.TOMLDecodeError):
    build = {}
builder = build.get("builder") or "make"
produces = list(build.get("produces") or [])
make_targets = list(build.get("make_targets") or [])
cmake_targets = list(build.get("cmake_targets") or [])
if variant == "legacy-app":
    builder = "make"
    produces = [p for p in produces if p.startswith("bin/")][:1]
    make_targets = ["all"]
    cmake_targets = []
result = artifacts.prepare(
    src,
    cache=cache,
    jobs=int(os.environ.get("NATIVE_BUILD_JOBS", "2")),
    mode="reuse",
    builder=builder,
    make_targets=make_targets,
    cmake_targets=cmake_targets,
    produces=produces,
)
if result.get("entry"):
    print(result["entry"])
    sys.exit(0)
print(result.get("error", "artifact preparation failed"), file=sys.stderr)
sys.exit(1)
PY
}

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
  local root="${SHELL_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/vb-shell-build-cache}"
  mkdir -p "$root" 2>/dev/null || return 1
  _native_prepare_entry "$src" "$root"
}

NATIVE_BUILD_JOBS="${NATIVE_BUILD_JOBS:-2}"

_native_copy_entry() {
  local entry="$1" dest="$2"
  if [[ -z $entry || ! -d "$entry/bin" ]]; then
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
  _native_copy_entry "$entry" "$dest"
}

# native_build_legacy_app <source-dir> <build-dir>
#
# Builds the retained Makefile variant of a component that now declares a
# CMake builder. Used only for the Text Editor pilot's dual-build check
# until the per-component Makefile is removed; still goes through the
# same runner artifact manager and cache.
native_build_legacy_app() {
  local src="$1" dest="$2"
  local root="${SHELL_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/vb-shell-build-cache}"
  local entry
  mkdir -p "$root" 2>/dev/null || return 1
  entry="$(_native_prepare_entry "$src" "$root" legacy-app)" || return 1
  if [[ -z $entry || ! -d "$entry/bin" ]]; then
    printf 'native_build_legacy_app: no prepared artifact for %s\n' "$src" >&2
    return 1
  fi
  _native_copy_entry "$entry" "$dest"
}
