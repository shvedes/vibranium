#!/bin/bash

helpers::log::info "Configuring system"

# Packaged system integration files ship from /usr/share and /usr/lib (never
# /etc). extras/usr mirrors the target filesystem for the checkout installer.
for tree in share lib; do
  src_root="$VIBRANIUM/extras/usr/$tree"
  [[ -d "$src_root" ]] || continue
  while IFS= read -r -d '' entry; do
    rel="${entry#"$src_root"/}"
    helpers::copy "$entry" "/usr/$tree/$rel"
  done < <(find "$src_root" -type f -print0 | LC_ALL=C sort -z)
done
