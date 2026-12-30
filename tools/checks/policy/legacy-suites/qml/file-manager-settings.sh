t_section "settings dialog controls write preferences"
cat > "$TMP/settings-steps.json" <<EOF
[{"do":"waitBackend"},{"do":"open","path":"$FIX/docs"},
 {"do":"wait","ms":200},{"do":"settingsOpen"},{"do":"wait","ms":150},
 {"do":"settingsChoose","mode":"home"},{"do":"wait","ms":150},
 {"do":"settingsToggle","preference":"thumbnailImages","checked":false},
 {"do":"wait","ms":150},
 {"do":"settingsState","mode":"home","preference":"thumbnailImages"},
 {"do":"quit"}]
EOF
run_app "$TMP/settings.log" --probe-drive "$TMP/settings-steps.json"
t_eq "settings probe exits 0" "0" "$?"
t_eq "settings open step succeeds" "true" "$(kv "$TMP/settings.log" step3_settings_open)"
t_eq "startup choice step finds the control" "true" "$(kv "$TMP/settings.log" step5_settings_choice)"
t_eq "thumbnail toggle step finds the control" "true" "$(kv "$TMP/settings.log" step7_settings_toggle)"
SETTINGS_STATE="$(grep -a 'KV step9_settings_state=' "$TMP/settings.log" | tail -n1 | sed 's/^.*KV step9_settings_state=//')"
t_eq "startup choice and thumbnail toggle update preferences and controls" \
  "true home false true false" \
  "$(printf '%s' "$SETTINGS_STATE" | jq -r '"\(.open) \(.startupMode) \(.thumbnailImages) \(.choiceSelected) \(.toggleChecked)"')"
warn_gate "$TMP/settings.log" "settings probe"
