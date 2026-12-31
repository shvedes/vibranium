#!/bin/bash

# wshift is optional until a pinned commit/package is available; Vibranium
# never builds unpinned remote HEAD as root. Install a pinned wshift manually
# if Night Light is needed.
helpers::log::info "Skipping unpinned wshift build (optional; see docs/user/night-light.md)"
exit 0
