#!/bin/bash

apps_dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$apps_dir"

# Archive handling now lives in the native file manager; xarchiver is gone.
update-desktop-database "$apps_dir"
