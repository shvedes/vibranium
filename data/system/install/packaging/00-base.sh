#!/bin/bash

mapfile -t packages < <(grep -Ev '^(#|$)' "$VIBRANIUM/data/system/install/vb-base.pkgs")
mapfile -t fonts < <(grep -Ev '^(#|$)' "$VIBRANIUM/data/system/install/vb-fonts.pkgs")

# Keep hardware-detected packages (btrfs, nvme, ntfs, sata)
# added by the hardware phase before this one
mapfile -t hardware < /tmp/vibranium.packages 2> /dev/null || true

packages+=(${fonts[@]})

if [[ "$CHASSIS_TYPE" != vm ]]; then
  packages+=(
    bluez bluez-utils bluetui
    ddcutil wireless-regdb
    json-c wayland
  )
fi

# VMware guests need open-vm-tools for display resizing, clipboard and the
# vmwgfx driver to work well with Hyprland.
if [[ "$CHASSIS_TYPE" == vm && "$(systemd-detect-virt 2> /dev/null)" == vmware ]]; then
  packages+=(open-vm-tools)
fi

rm -f /tmp/vibranium.packages

for pkg in "${packages[@]}" "${hardware[@]}"; do
  printf "%s\n" "$pkg" >>/tmp/vibranium.packages
done
