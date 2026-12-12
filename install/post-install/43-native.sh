#!/bin/bash

helpers::log::info "Building native components"

if ! "$VIBRANIUM/bin/vb-native" reconcile HEAD; then
  helpers::log::warn "Native component build failed. Install gcc, make, pkgconf and qt6-base, then run: vb-native reconcile HEAD"
  exit 1
fi

"$VIBRANIUM/bin/vb-native" verify --required HEAD

# Fresh installs mark every migration done without running it (40-migrations),
# so run the registrations that only it performs explicitly here: the
# FileChooser portal backend (1797200000) and the desktop entry /
# FileManager1 activation (1797400000). Existing installs get both from
# the migrations on update. A failed run removes its pre-seeded marker,
# so the next vb-update retries it instead of skipping a registration
# that never landed.
MIGRATION_STATE="${VIBRANIUM_STATE:-$HOME/.local/state/vibranium}/migrations"
for migration in 1797200000 1797400000; do
  if [[ -f "$VIBRANIUM/migrations/$migration.sh" ]]; then
    if ! bash "$VIBRANIUM/migrations/$migration.sh"; then
      helpers::log::warn "$migration failed during fresh install; its marker was removed so the next update retries it"
      rm -f "$MIGRATION_STATE/$migration.sh" "$MIGRATION_STATE/skipped/$migration.sh"
    fi
  fi
done
