#!/bin/bash
# Prepare the package update source cache for release/upstream channels. A
# blobless partial clone keeps the first background check small; checkout of
# the selected revision fetches only the blobs it needs.

prepare_package_source_cache() {
  local source_cache="${XDG_CACHE_HOME:-$HOME/.cache}/vibranium/source"
  local repo_url="${VB_INSTALL_REPO_URL:-https://github.com/shvedes/vibranium}"

  mkdir -p "$source_cache"
  if [[ ! -d "$source_cache/.git" ]]; then
    git -C "$source_cache" init -q
  fi
  if git -C "$source_cache" remote get-url origin > /dev/null 2>&1; then
    git -C "$source_cache" remote set-url origin "$repo_url"
  else
    git -C "$source_cache" remote add origin "$repo_url"
  fi
  git -C "$source_cache" config remote.origin.promisor true
  git -C "$source_cache" config remote.origin.partialclonefilter blob:none
}
