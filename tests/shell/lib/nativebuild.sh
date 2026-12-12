#!/bin/bash
# Cached, parallel native builds for suites that exercise a C++ backend.
#
# A suite that drives the real binary has to compile it first, and several
# suites build the same component. Rebuilding fifteen translation units from
# scratch on every run is the largest fixed cost in the static layer, so this
# helper:
#
#   * fingerprints every input (sources, headers, Makefile, included .mk
#     files, compiler and optional pkg-config dependencies) and keys the cache
#     on it, so a stale binary can never be served;
#   * builds the cache miss inside a private directory and publishes it with a
#     rename, so a concurrent reader sees a complete tree and two racing
#     builders cannot leave a half-written entry;
#   * copies a hit into the caller's build directory, which keeps the tested
#     path identical to an uncached build;
#   * caps make parallelism at a small budget rather than nproc, because the
#     runner already runs suites concurrently.
#
# A cache hit is only taken when the expected artifact exists, so a failed or
# truncated publish is rebuilt instead of reused.
#
# Callers must source lib.sh first: the cache root defaults under TMPDIR and
# SHELL_TEST_CACHE_DIR, both of which lib.sh establishes.

NATIVE_BUILD_JOBS="${NATIVE_BUILD_JOBS:-$(( $(nproc) < 4 ? $(nproc) : 4 ))}"

# native_build_root prints the cache root, creating it when possible.
native_build_root() {
  local root="${SHELL_TEST_CACHE_DIR:-${TMPDIR:-/tmp}/vb-shell-build-cache}"
  mkdir -p "$root" 2>/dev/null || return 1
  printf '%s' "$root"
}

# _native_fingerprint <dir>... - every build input's identity.
#
# Sizes and mtimes are enough: a source edit changes one or both, and a
# checkout that rewrites files without changing them produces the same binary.
_native_fingerprint() {
  local dir
  for dir in "$@"; do
    [[ -d $dir ]] || continue
    printf 'dir:%s\n' "$dir"
    find "$dir" -type f \
      \( -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.h' \
         -o -name '*.hpp' -o -name 'Makefile' -o -name '*.mk' \) \
      -printf '%p %s %T@\n' 2>/dev/null | LC_ALL=C sort
  done
  printf 'cxx:%s\n' "$(c++ --version 2>/dev/null | head -1)"
  printf 'make:%s\n' "$(make --version 2>/dev/null | head -1)"
  # Optional codecs change CPPFLAGS and the linked libraries. Their versions
  # are part of the input for the same reason the compiler's is.
  printf 'pkgs:%s\n' "$(pkg-config --modversion Qt6Core gio-2.0 gio-unix-2.0 \
    libmediainfo libarchive liblzma libzip vips libffmpegthumbnailer \
    libavformat libavutil 2>/dev/null | paste -sd, -)"
}

# native_build <source-dir> <build-dir> [input-dir...]
#
# Builds <source-dir> into <build-dir> with `make BUILD_DIR=...`, reusing a
# cached tree when the fingerprint matches. Extra input directories (shared
# build.mk files, a linked static library) are part of the key. Returns make's
# status; on a cache hit that is 0.
native_build() {
  local src="$1" dest="$2"
  shift 2
  local name key entry tmp rc root
  name="$(basename "$src")"

  if ! root="$(native_build_root)"; then
    make -C "$src" -s -j"$NATIVE_BUILD_JOBS" BUILD_DIR="$dest"
    return
  fi

  key="$(_native_fingerprint "$src" "$@" | cksum | awk '{ print $1 "-" $2 }')"
  entry="$root/$name-$key"

  if [[ -d $entry/bin ]] && [[ -n $(ls -A "$entry/bin" 2>/dev/null) ]]; then
    rm -rf "$dest"
    cp -a "$entry" "$dest" 2>/dev/null && return 0
    # A cache entry that cannot be copied is not usable; fall through to a
    # build rather than failing the suite over cache plumbing.
    rm -rf "$dest"
  fi

  tmp="$root/.$name.$$.$RANDOM"
  rm -rf "$tmp"
  if make -C "$src" -s -j"$NATIVE_BUILD_JOBS" BUILD_DIR="$tmp"; then
    rc=0
  else
    rc=$?
    rm -rf "$tmp"
    return $rc
  fi

  # A concurrent run with the same key may have published first. Losing the
  # rename is not an error: both trees come from the same inputs.
  mv "$tmp" "$entry" 2>/dev/null || rm -rf "$tmp"
  if [[ -d $entry/bin ]]; then
    find "$root" -maxdepth 1 -type d -name "$name-*" -printf '%T@ %p\n' 2>/dev/null |
      LC_ALL=C sort -n | head -n -4 | cut -d' ' -f2- |
      while IFS= read -r stale; do rm -rf "$stale"; done
  fi

  rm -rf "$dest"
  cp -a "$entry" "$dest" 2>/dev/null
  return $rc
}
