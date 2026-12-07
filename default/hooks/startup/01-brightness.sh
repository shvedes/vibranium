#!/bin/bash

# Get all active monitor names from Hyprland.
MONITOR_LIST=$(hyprctl -j monitors | jq -r '.[].name')

if [[ -z "$MONITOR_LIST" ]]; then
  exit 0
fi

if [[ -f "$VIBRANIUM_STATE/monitors" ]]; then
  read -r HEADER < "$VIBRANIUM_STATE/monitors"
fi

if [[ "$HEADER" != "# output:i2c:level:mult" ]]; then
  exit 0
fi

# Cached monitor data:
#   BUS    -> DDC/CI bus number
#   CACHED -> Cached hardware brightness
declare -A BUS CACHED

while IFS=: read -r output i2c level _; do
  # Ignore comments and empty lines.
  if [[ "$output" != \#* && -n "$output" ]]; then

    # Cache the DDC/CI bus.
    if [[ -n "$i2c" ]]; then
      BUS[$output]="$i2c"
    fi

    # Cache the last known hardware brightness.
    if [[ -n "$level" ]]; then
      CACHED[$output]="$level"
    fi
  fi
done < "$VIBRANIUM_STATE/monitors"

# Synchronize cached brightness with actual monitor brightness.
while IFS= read -r monitor; do
  cached="${CACHED[$monitor]:-}"
  bus="${BUS[$monitor]:-}"

  # Skip monitors without cached state or DDC support.
  if [[ -n "$cached" && -n "$bus" ]]; then

    raw=$(ddcutil --bus "$bus" getvcp 10 2> /dev/null)

    # Parse the current hardware brightness.
    if [[ "$raw" =~ current\ value\ =\ +([0-9]+) ]]; then
      actual="${BASH_REMATCH[1]}"

      # Update the cache only if hardware changed externally.
      if [[ "$cached" != "$actual" ]]; then
        vb-core-brightness --quiet --set "$actual" --monitor "$monitor"
      fi
    fi
  fi
done <<< "$MONITOR_LIST"
