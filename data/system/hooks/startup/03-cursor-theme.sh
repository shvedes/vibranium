#!/bin/bash

# Re-apply the daemon-committed cursor pair for this session
# (Hyprland setcursor and the session environment are runtime-only;
# gsettings and the GTK configs persist with their last values).
vibranium cursor apply
