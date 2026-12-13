#!/bin/bash
# Suite: Open With regression with a real isolated desktop entry.
#
# A right-click on a text file must not raise an error, the cascade must list
# the association, and both the cascade and the picker must launch the selected
# application with the intended path. The fixture executable records argv, so
# an IPC success alone cannot pass this suite.
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/qmlprobe.sh"

t_init "file-manager-openwith-regression" "Open With discovery and actual launching"

require_qs
# Runner resolves this backend only via the declared file-manager
# artifact (fail-closed below if unset); VB_TEST_RUN_ID is set only by
# the runner. Direct runs keep the legacy dev-build fallback.
if [[ -z ${VB_TEST_RUN_ID:-} ]]; then
  export VIBRANIUM_FILE_MANAGER_BACKEND="${VIBRANIUM_FILE_MANAGER_BACKEND:-$VIBRANIUM_DIR/native/apps/file-manager/build/bin/vb-file-manager}"
elif [[ -z ${VIBRANIUM_FILE_MANAGER_BACKEND:-} ]]; then
  t_block "vb-file-manager: declared artifact env VIBRANIUM_FILE_MANAGER_BACKEND unset under runner"
fi
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/vb-fm-openwith-qml.XXXXXX")"
mkdir -p "$ROOT/files" "$ROOT/data/applications" "$ROOT/config" "$ROOT/out" "$ROOT/state"
printf 'hello\n' > "$ROOT/files/note.txt"
cat > "$ROOT/out/probe.sh" <<'SH'
#!/bin/sh
printf '%s\n' "$@" >> "$VB_FM_OPEN_OUT/argv.txt"
SH
chmod +x "$ROOT/out/probe.sh"
cat > "$ROOT/data/applications/alpha-probe.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Alpha Probe
Exec=$ROOT/out/probe.sh %f
Icon=utilities-terminal
MimeType=text/plain;
EOF
printf '[Added Associations]\ntext/plain=alpha-probe.desktop;\n' > "$ROOT/config/mimeapps.list"
export XDG_CURRENT_DESKTOP="Hyprland"
export XDG_DATA_HOME="$ROOT/data"
export XDG_CONFIG_HOME="$ROOT/config"
export XDG_DATA_DIRS="$ROOT/data:/usr/share"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$ROOT/no-bus"
export VB_FM_OPEN_DIR="$ROOT/files"
export VB_FM_OPEN_OUT="$ROOT/out"
export VIBRANIUM_STATE="$ROOT/state"
trap_add 'rm -rf "${ROOT:-}"; qp_teardown'

if ! qp_run "$TESTS_SHELL_DIR/suites/qml/probes/file-manager-openwith-regression.qml" 30; then
  t_no "the Open With probe reached ##DONE##" \
    "$(printf 'probe did not finish.\n%s' "$(qp_out | tail -30)")"
else
  t_eq "the Open With probe ran without throwing" "" "$(qp_get error)"
  qp_assert "right-clicking a text file raises no error" menuNoError true
  qp_assert "the row menu contains Open with" menuHasOpenWith true
  qp_assert "the menu captured a keyed target" menuTargetKeyed true
  qp_assert "_prepareArgs upgrades a current path to a keyed identity" preparedKeyed true
  qp_assert "association resolution raises no error" associationsNoError true
  t_contains "the association list contains the fixture app" "alpha-probe.desktop" \
    "$(qp_get associationIds)"
  qp_assert "the cascade contains the associated application" cascadeHasApplication true
  qp_assert "the picker captured a keyed target" pickerTargetKeyed true
  qp_assert "the picker lists the associated application" pickerHasApplication true
  qp_assert "the picker launched the chosen application" pickerLaunched true
  if [[ -f "$ROOT/out/argv.txt" ]]; then
    t_eq "the application received the intended path" "$ROOT/files/note.txt" \
      "$(head -1 "$ROOT/out/argv.txt")"
    t_eq "both cascade and picker launched the application" "2" \
      "$(grep -c "^$(printf '%s' "$ROOT/files/note.txt" | sed 's/[.[\*^$()+?{|]/\\&/g')$" "$ROOT/out/argv.txt")"
  else
    t_no "the application recorded its argv" "argv.txt missing"
  fi
fi

t_summary
