#!/bin/bash

# Stop forcing Chromium onto the GPU in virtual machines, where it crashes at
# startup on vmwgfx. Fresh installs get this from
# install/post-install/00-configs.sh. Idempotent: safe to re-run.
[[ "${CHASSIS_TYPE:-$(hostnamectl chassis)}" == vm ]] || exit 0

flags="${XDG_CONFIG_HOME:-$HOME/.config}/chromium-flags.conf"
[[ -f "$flags" ]] || exit 0

sed -i --follow-symlinks '/^--ignore-gpu-blocklist$/d' "$flags"
