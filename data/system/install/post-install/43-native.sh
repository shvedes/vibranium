#!/bin/bash

helpers::log::info "Building native components"

if ! "$VIBRANIUM/src/commands/vb-native" reconcile HEAD; then
  helpers::log::warn "Native component build failed. Install clang, make, pkgconf and qt6-base, then run: vb-native reconcile HEAD"
  exit 1
fi

"$VIBRANIUM/src/commands/vb-native" verify --required HEAD

# Fresh installs mark every migration done without running it (40-migrations),
# so run the consolidated standalone data migration explicitly here. The
# activation files and units are linked by vb-native reconcile; the migration
# enables vibranium-clipboard, whose unit 20-systemd runs too early to see.
# Existing installs get all migrations on update. A failed run removes its
# pre-seeded marker, so the next vb-update retries it instead of skipping data
# that never landed.
MIGRATION_STATE="${VIBRANIUM_STATE:-$HOME/.local/state/vibranium}/migrations"
for migration in 1798900000; do
  if [[ -f "$VIBRANIUM/migrations/$migration.sh" ]]; then
    if ! bash "$VIBRANIUM/migrations/$migration.sh"; then
      helpers::log::warn "$migration failed during fresh install; its marker was removed so the next update retries it"
      rm -f "$MIGRATION_STATE/$migration.sh" "$MIGRATION_STATE/skipped/$migration.sh" \
        "$MIGRATION_STATE/.hashes/$migration.sh"
    fi
  fi
done
