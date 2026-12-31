#!/bin/bash

export _VB_BACKUP_ROOT="${_VB_BACKUP_ROOT:-$HOME/.local/state/vibranium/backup}"
# Each install run writes to its own folder so a reinstall backs up edited
# user files again instead of skipping them because an earlier run already
# captured the pre-first-install version.
_VB_BACKUP_RUN="${_VB_BACKUP_RUN:-}"
if [[ -n "$_VB_BACKUP_RUN" ]]; then
  export _VB_BACKUP_HOME_STORE="$_VB_BACKUP_ROOT/$_VB_BACKUP_RUN/home"
  export _VB_BACKUP_SYSTEM_STORE="$_VB_BACKUP_ROOT/$_VB_BACKUP_RUN/system"
else
  export _VB_BACKUP_HOME_STORE="$_VB_BACKUP_ROOT/home"
  export _VB_BACKUP_SYSTEM_STORE="$_VB_BACKUP_ROOT/system"
fi

# Decide whether a path needs sudo to touch.
helpers::_needs_sudo() {
  local path="$1"
  while [[ ! -e "$path" && ! -L "$path" && "$path" != "/" && -n "$path" ]]; do
    path="${path%/*}"
  done
  [[ -z "$path" ]] && path="/"
  [[ ! -O "$path" && ! -w "$path" ]]
}

# Print the sudo command to use for a path, or nothing for plain $HOME paths.
# Usage: local as_root; as_root=$(helpers::_sudo_for "$path"); $as_root cp...
helpers::_sudo_for() {
  if helpers::_needs_sudo "$1"; then
    printf 'sudo'
  fi
}

# Map an original absolute path to its backup path and manifest file.
# Sets the globals _VB_BK_PATH and _VB_BK_MANIFEST.
helpers::_resolve_backup_path() {
  local original="$1"
  local store rel manifest_dir

  if [[ "$original" == "$HOME" || "$original" == "$HOME"/* ]]; then
    store="$_VB_BACKUP_HOME_STORE"
    rel="${original#"$HOME"/}"
  else
    store="$_VB_BACKUP_SYSTEM_STORE"
    rel="${original#/}"
  fi

  _VB_BK_PATH="$store/$rel"

  manifest_dir="${store%/*}"
  [[ "$manifest_dir" == "$store" ]] && manifest_dir="."

  _VB_BK_MANIFEST="$manifest_dir/manifest.log"
}

# Back up a single path (file, directory, or symlink) if it currently
# exists and has not been backed up before. An optional second argument is
# the incoming source: when the existing file already has that same content
# it is not a user edit worth preserving (a reinstall of the shipped file
# must not shadow an earlier real backup).
helpers::backup_path() {
  local original="$1" incoming="${2:-}"
  local as_root kind
  local bk_dir manifest_dir

  # Nothing on disk, nothing to preserve.
  if [[ ! -e "$original" && ! -L "$original" ]]; then
    return 0
  fi

  if [[ -n "$incoming" ]]; then
    if [[ -f "$incoming" && -f "$original" ]] && cmp -s "$incoming" "$original"; then
      return 0
    fi
    if [[ -L "$incoming" && -L "$original" ]] &&
       [[ "$(readlink "$incoming")" == "$(readlink "$original")" ]]; then
      return 0
    fi
  fi

  helpers::_resolve_backup_path "$original"

  # Already captured on an earlier run; never overwrite a real backup
  if [[ -e "$_VB_BK_PATH" || -L "$_VB_BK_PATH" ]]; then
    return 0
  fi

  as_root=$(helpers::_sudo_for "$_VB_BK_PATH")

  bk_dir="${_VB_BK_PATH%/*}"
  [[ "$bk_dir" == "$_VB_BK_PATH" ]] && bk_dir="."

  $as_root mkdir -p "$bk_dir"

  if ! $as_root cp -a "$original" "$_VB_BK_PATH" 2> /dev/null; then
    helpers::log::warn "Could not back up ${original}, continuing without a backup for it"
    return 1
  fi

  if [[ -L "$original" ]]; then
    kind="symlink"
  elif [[ -d "$original" ]]; then
    kind="dir"
  else
    kind="file"
  fi

  manifest_dir="${_VB_BK_MANIFEST%/*}"
  if [[ "$manifest_dir" == "$_VB_BK_MANIFEST" ]]; then
    manifest_dir="."
  fi

  $as_root mkdir -p "$manifest_dir"

  printf '%(%Y-%m-%d %H:%M:%S)T\t%s\t%s\t%s\n' -1 \
    "$original" "$_VB_BK_PATH" "$kind" | $as_root tee -a "$_VB_BK_MANIFEST"

  return 0
}

# Write stdin (typically a heredoc) to a file, backing up whatever was there before.
helpers::write_file() {
  local dest="$1"
  local as_root
  local dir

  helpers::backup_path "$dest"

  dir="${dest%/*}"

  if [[ "$dir" == "$dest" ]]; then
    dir="."
  elif [[ -z "$dir" ]]; then
    dir="/"
  fi

  as_root=$(helpers::_sudo_for "$dest")
  $as_root mkdir -p "$dir"
  $as_root tee "$dest"
}

# Copy a single file, or a whole directory tree, onto a destination,
# backing up every destination path that already exists and is about to
# be overwritten.
#
# If src is a directory, its contents are merged into dest (dest is
# created if missing); pre-existing files in dest that have no
# counterpart in src are left untouched.
helpers::copy() {
  local src="$1" dest="$2"
  local as_root target rel entry
  local target_dir

  as_root=$(helpers::_sudo_for "$dest")

  if [[ -d "$src" && ! -L "$src" ]]; then
    while IFS= read -r -d '' entry; do
      rel="${entry#"$src"/}"
      helpers::backup_path "$dest/$rel" "$entry"
    done < <(find "$src" \( -type f -o -type l \) -print0)

    $as_root mkdir -p "$dest"
    $as_root cp -aT --no-preserve=ownership "$src" "$dest"
  else
    target="$dest"
    [[ -d "$dest" ]] && target="$dest/$(basename "$src")"

    helpers::backup_path "$target" "$src"

    target_dir="${target%/*}"
    if [[ "$target_dir" == "$target" ]]; then
      target_dir="."
    fi

    $as_root mkdir -p "$target_dir"
    $as_root cp -a --no-preserve=ownership "$src" "$target"
  fi
}

# Create or update a symlink, backing up whatever real file or different
# symlink previously occupied that path.
helpers::symlink() {
  local target="$1" linkpath="$2"
  local as_root
  local dir

  if [[ -L "$linkpath" && "$(readlink "$linkpath")" == "$target" ]]; then
    return 0
  fi

  helpers::backup_path "$linkpath"

  as_root=$(helpers::_sudo_for "$linkpath")

  dir="${linkpath%/*}"
  if [[ "$dir" == "$linkpath" ]]; then
    dir="."
  fi

  $as_root mkdir -p "$dir"
  $as_root ln -sf "$target" "$linkpath"
}

# In-place sed, backing up the file first.
# Usage: helpers::sed "$file" -Ei 's/foo/bar/'
helpers::sed() {
  local file="$1"
  shift
  local as_root
  as_root=$(helpers::_sudo_for "$file")

  helpers::backup_path "$file"
  $as_root sed -i "$@" "$file"
}

# Append a line to a file only if a marker string is not already present,
# backing up the file first.
helpers::append_once() {
  local file="$1" marker="$2" text="$3"
  local as_root
  local dir

  as_root=$(helpers::_sudo_for "$file")

  if [[ -f "$file" ]] && $as_root grep -qF "$marker" "$file" 2> /dev/null; then
    return 0
  fi

  helpers::backup_path "$file"

  dir="${file%/*}"
  if [[ "$dir" == "$file" ]]; then
    dir="."
  fi

  $as_root mkdir -p "$dir"
  printf '%s\n' "$text" | $as_root tee -a "$file"
}

# Remove a file, directory, or symlink, backing it up first.
helpers::remove() {
  local path="$1"
  local as_root

  if [[ ! -e "$path" && ! -L "$path" ]]; then
    return 0
  fi

  as_root=$(helpers::_sudo_for "$path")

  helpers::backup_path "$path"
  $as_root rm -rf "$path"
}

# Print every backup captured so far, across all runs and both stores, oldest first.
helpers::backup_list() {
  local manifest root_manifest="$_VB_BACKUP_ROOT/manifest.log"

  [[ -f "$root_manifest" ]] && cat "$root_manifest"

  for manifest in "$_VB_BACKUP_ROOT"/*/manifest.log; do
    [[ -f "$manifest" ]] || continue
    cat "$manifest"
  done
}

# Print home/system store roots for every run, newest first.
helpers::_backup_stores_newest_first() {
  local run_dir store i stores=()
  for run_dir in "$_VB_BACKUP_ROOT"/*/; do
    [[ -d "$run_dir" ]] || continue
    stores+=("${run_dir%/}")
  done
  for ((i = ${#stores[@]} - 1; i >= 0; i--)); do
    printf '%s/home\n%s/system\n' "${stores[i]}" "${stores[i]}"
  done
  printf '%s\n' "$_VB_BACKUP_ROOT/home" "$_VB_BACKUP_ROOT/system"
}

# Restore a single path from its most recent backup, overwriting whatever is
# currently there. Returns 1 if no backup exists for that path.
helpers::backup_restore() {
  local original="$1"
  local as_root dir store found="" home_store="$_VB_BACKUP_HOME_STORE" system_store="$_VB_BACKUP_SYSTEM_STORE"

  if [[ "$original" == "/" ]]; then
    helpers::log::error "Refusing to restore root filesystem"
    return 1
  fi

  while IFS= read -r store; do
    if [[ "$original" == "$HOME" || "$original" == "$HOME"/* ]]; then
      _VB_BACKUP_HOME_STORE="$store"
    else
      _VB_BACKUP_SYSTEM_STORE="$store"
    fi
    helpers::_resolve_backup_path "$original"
    if [[ -e "$_VB_BK_PATH" || -L "$_VB_BK_PATH" ]]; then
      found="$_VB_BK_PATH"
      break
    fi
  done < <(helpers::_backup_stores_newest_first)
  _VB_BACKUP_HOME_STORE="$home_store"
  _VB_BACKUP_SYSTEM_STORE="$system_store"

  if [[ -z "$found" ]]; then
    helpers::log::error "No backup found for ${original}"
    return 1
  fi

  as_root=$(helpers::_sudo_for "$original")

  dir="${original%/*}"
  if [[ "$dir" == "$original" ]]; then
    dir="."
  fi

  $as_root mkdir -p "$dir"

  # Clear whatever currently sits at the path first. Without this, cp
  # refuses to write through an existing symlink, and a directory vs.
  # file type mismatch between the current path and the backup would
  # also fail.
  $as_root rm -rf "$original"
  $as_root cp -a --no-preserve=ownership "$found" "$original"

  helpers::log::success "Restored ${original} from backup"
}
