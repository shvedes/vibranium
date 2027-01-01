#!/bin/bash

helpers::log::info "Installing TUIs"

# The shipped TUI entries are generated files. Remove the previous copies so a
# rerun of the installer does not stop at vb-tui-install's already-installed
# guard; user-created entries with other names are untouched.
for tui in "System Monitor" "Video Downloader" "Man Page Viewer"; do
	rm -f -- "${XDG_DATA_HOME:-$HOME/.local/share}/applications/TUI - $tui.desktop"
done

vb-tui-install \
	--exec btop \
	--name 'System Monitor' \
	--icon 'utilities-system-monitor' \
	--category 'System' \
	--keywords 'Resource;Network;Disk;GPU;Process'

vb-tui-install \
	--exec vb-util-yt-dlp \
	--name 'Video Downloader' \
	--category 'Utilities' \
	--icon 'video'

vb-tui-install \
	--exec vb-cmd-manpager \
	--name 'Man Page Viewer' \
	--category 'Utilities;System' \
	--icon 'bookworm'
