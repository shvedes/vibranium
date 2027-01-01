#!/bin/bash

helpers::log::info "Installing MPV theme"
if [[ -d "$HOME/.config/mpv" ]] && [[ -n "$(find "$HOME/.config/mpv" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
	helpers::log::info "MPV config already exists; keeping it"
else
	git clone https://github.com/noelsimbolon/mpv-config "$HOME/.config/mpv"
fi
