#!/bin/bash

helpers::log::info "Building native components"

if ! "$VIBRANIUM/bin/vb-native" reconcile HEAD; then
  helpers::log::warn "Native component build failed. Install gcc, make, pkgconf and qt6-base, then run: vb-native reconcile HEAD"
  exit 1
fi

"$VIBRANIUM/bin/vb-native" verify --required HEAD
