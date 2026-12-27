#!/bin/bash

# Hyprland aborts at startup when VMware exposes no 3D device: vmwgfx then has
# only the legacy shader model and EGL cannot initialise. The setting lives on
# the VMware host, so the installer can only report it.
if [[ "$CHASSIS_TYPE" == vm && "$(systemd-detect-virt 2> /dev/null)" == vmware ]] &&
	sudo dmesg 2> /dev/null | grep -q 'vmwgfx.*Available shader model: Legacy'; then
	helpers::log::warn "3D acceleration is off for this VM, so Hyprland will not start"
	helpers::log::warn "Shut the VM down and enable Display > Accelerate 3D graphics in its VMware settings"
fi
