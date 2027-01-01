#!/bin/bash

helpers::log::info "Setting up systemd units"

system_services=(
	"ly@tty1"
	"power-profiles-daemon"
)

user_services=(
	"vibranium-shell"
	"vibranium-equalizer"
	"vibranium-audio"
	"vibranium-audio.path"
)

# vibranium-clipboard is not listed: its unit ships with the native generation,
# which 43-native.sh builds later. The migration that script runs enables it.

if [[ "$CHASSIS_TYPE" != vm ]]; then
	system_services+=("bluetooth")
fi

if [[ "$CHASSIS_TYPE" == vm && "$(systemd-detect-virt 2> /dev/null)" == vmware ]]; then
	system_services+=("vmtoolsd" "vmware-vmblock-fuse")
fi

user_timers=(
	"vibranium-update"
)

masked_user_services=("at-spi-dbus-bus")

for service in "${system_services[@]}"; do
	sudo systemctl enable "$service"
done

# Package mode enables the preset user units through vb-setup (the units ship
# in /usr/lib/systemd/user); checkout mode enables its user copies here.
if [[ "${VB_INSTALL_MODE:-checkout}" != package ]]; then
	for service in "${user_services[@]}"; do
		systemctl --user enable "$service"
	done

	for timer in "${user_timers[@]}"; do
		systemctl --user enable "${timer}.timer"
	done

	for service in "${masked_user_services[@]}"; do
		systemctl --user mask "$service"
	done
fi
