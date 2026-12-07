#!/bin/bash

# wshift is the night light engine. It is not packaged in the AUR, so the
# binary and its user unit are built from source once during installation;
# the control socket is what Vibranium talks to at runtime.

if [[ "$CHASSIS_TYPE" == vm ]]; then
  exit 0
fi

helpers::log::info "Installing wshift"

"$VIBRANIUM/bin/vb-setup-wshift" || {
  helpers::log::error "wshift could not be installed"
  exit 1
}
