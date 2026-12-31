#!/bin/bash
# vb-needs-root: true

# Install Qt6 Svg on existing installs. The YouTube Music backend
# builds and runs against Qt6Svg (QSvgRenderer tray icons); fresh
# installs already get it from data/system/install/vb-base.pkgs.
if ! vb-pkg-install --embedded -- qt6-svg; then
  echo "Failed to install qt6-svg" >&2
  exit 1
fi
