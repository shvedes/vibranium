#!/bin/bash
# vb-needs-root: true

# Install and enable open-vm-tools on existing VMware installs. Fresh
# installs get it from data/system/install/packaging/00-base.sh and
# data/system/install/post-install/20-systemd.sh.
[[ "$(systemd-detect-virt 2> /dev/null)" == vmware ]] || exit 0

if ! vb-pkg-install --embedded -- open-vm-tools; then
  echo "Failed to install open-vm-tools" >&2
  exit 1
fi

sudo systemctl enable --now vmtoolsd vmware-vmblock-fuse || exit 1
