#!/bin/bash

apps_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$apps_dir"

# Archive Manager
cp /usr/share/applications/xarchiver.desktop "$apps_dir"
sed -i '/Name=/s/Name=.*/Name=Archive Manager/' "$apps_dir/xarchiver.desktop"

update-desktop-database "$apps_dir"
