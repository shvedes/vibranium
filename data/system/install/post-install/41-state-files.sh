#!/bin/bash

if [[ "${VB_INSTALL_MODE:-checkout}" == package ]]; then
  exit 0
fi


# First run marker
: > "$HOME/.local/state/vibranium/first-run"
