#!/bin/bash

PACMAN_CONF="/etc/pacman.conf"

helpers::log::info "Configuring pacman"

grep -qE '^\[multilib\]' "$PACMAN_CONF" ||
	helpers::sed "$PACMAN_CONF" -E '/\[multilib\]/,/^$/s/^#//'

sudo pacman -Syu --noconfirm
