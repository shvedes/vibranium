#!/bin/bash
# Suite: package-paths - package-mode session/desktop integration paths.
#
# Stages a disposable package prefix (static /usr roots), checks the generated
# units, presets, D-Bus/desktop templates, ALPM hook, uwsm env and vb-setup
# dotfile behaviour, then launches the staged Text Editor with no checkout,
# QML_IMPORT_PATH or generation env.

ORIG_TMPDIR="${TMPDIR:-/tmp}"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/harness.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../../tests/shell/lib/nativebuild.sh"

t_init "package-paths" "package-mode paths, units, vb-setup and staged app launch"

require_tools bash cp find grep mkdir mktemp python3 sed sort timeout

ROOT="$VIBRANIUM_DIR"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vb-package-paths.XXXXXX")"
trap_add 'chmod -R u+w "$TMP" 2>/dev/null || true; rm -rf "$TMP"'

ARTIFACT="$TMP/text-editor-artifact"
ARTIFACT_CACHE="$(mktemp -d "$ORIG_TMPDIR/vb-package-paths-cache.XXXXXX")"
trap_add 'chmod -R u+w "$ARTIFACT_CACHE" 2>/dev/null || true; rm -rf "$ARTIFACT_CACHE"'
export SHELL_TEST_CACHE_DIR="$ARTIFACT_CACHE"
if ! native_build "$ROOT/src/apps/text-editor" "$ARTIFACT" > "$TMP/native-build.log" 2>&1 ||
  [[ ! -x "$ARTIFACT/bin/vb-app-text-editor" ]]; then
  t_no "the Text Editor artifact is prepared" "$(tail -20 "$TMP/native-build.log")"
  t_summary
  exit 1
fi
t_ok "the Text Editor artifact is prepared" "$ARTIFACT"

PREFIX="$TMP/pkg"
"$ROOT/tools/package/stage.py" --prefix "$PREFIX" \
  --text-editor-artifact "$ARTIFACT" > "$TMP/stage.log" 2>&1
t_eq "the package layout stages successfully" "0" "$?"
USR="$PREFIX/usr"
SHELL_PREFIX="$TMP/pkg-shell"
"$ROOT/tools/package/stage.py" --prefix "$SHELL_PREFIX" --package vibranium-core > "$TMP/stage-shell.log" 2>&1
t_eq "the core package stages successfully" "0" "$?"
t_file "the core package installs shared QML under Vibranium/Common" \
  "$SHELL_PREFIX/usr/lib/vibranium/qml/Vibranium/Common/Context/qmldir"
t_no_file "the core package has no nested qml/qml tree" \
  "$SHELL_PREFIX/usr/lib/vibranium/qml/qml/Vibranium/Common/Context/qmldir"

t_section "layout-aware asset lookup covers checkout and package"
asset_expect() {
  local key=$1 checkout_rel=$2 installed_rel=$3 got
  got="$(VIBRANIUM="$ROOT" bash -c 'source "$1/src/commands/vb-lib-asset"; vb::asset "$2"' _ "$ROOT" "$key")"
  t_eq "checkout resolves $key" "$ROOT/$checkout_rel" "$got"
  t_eq "the checkout $key home exists" "yes" "$([[ -e "$got" ]] && echo yes || echo no)"
  got="$(VIBRANIUM="$USR/share/vibranium" bash -c 'source "$1/src/commands/vb-lib-asset"; vb::asset "$2"' _ "$ROOT" "$key")"
  t_eq "package resolves $key" "$USR/share/vibranium/$installed_rel" "$got"
  t_eq "the package $key home exists" "yes" "$([[ -e "$got" ]] && echo yes || echo no)"
}
asset_expect default/hypr data/hypr default/hypr
asset_expect default/themed data/templates default/themed
asset_expect default/uwsm data/system/uwsm default/uwsm
asset_expect default/hooks data/system/hooks default/hooks
asset_expect config data/skel/config config
asset_expect applications data/skel/applications applications
asset_expect extras data/system/extras extras
asset_expect install data/system/install install
asset_expect awk data/system/awk awk
asset_expect banner.txt data/system/banner.txt banner.txt

t_section "packaged editor theme copies from the staged extras home"
EDITOR_WORLD="$TMP/editor-world"
mkdir -p "$EDITOR_WORLD/home" "$EDITOR_WORLD/state"
env -i PATH="$USR/bin:/usr/bin:/bin" HOME="$EDITOR_WORLD/home" \
  VIBRANIUM="$USR/share/vibranium" VIBRANIUM_STATE="$EDITOR_WORLD/state" \
  "$USR/bin/vb-libalpm-editor-theme" code > "$EDITOR_WORLD/theme.log" 2>&1
t_eq "the packaged editor-theme helper succeeds from package roots" "0" "$?"
t_file "the VS Code extension is copied from the staged extras home" \
  "$EDITOR_WORLD/home/.vscode-oss/extensions/vibranium.theme/package.json"
t_true "the generated theme entry links to package state" \
  test -L "$EDITOR_WORLD/home/.vscode-oss/extensions/vibranium.theme/themes/vibranium.json"
t_eq "the theme link targets the package state payload" \
  "$EDITOR_WORLD/state/theme/vscode.json" \
  "$(readlink "$EDITOR_WORLD/home/.vscode-oss/extensions/vibranium.theme/themes/vibranium.json")"

t_section "package-owned layout"
t_file "the shell unit is under /usr/lib/systemd/user" "$USR/lib/systemd/user/vibranium-shell.service"
t_file "the daemon unit is under /usr/lib/systemd/user" "$USR/lib/systemd/user/vibranium.service"
t_file "the clipboard unit is under /usr/lib/systemd/user" "$USR/lib/systemd/user/vibranium-clipboard.service"
t_file "app activation units are under /usr/lib/systemd/user" "$USR/lib/systemd/user/app-org.vibranium.TextEditor.service"
t_file "the user preset is installed" "$USR/lib/systemd/user-preset/00-vibranium.preset"
t_file "the QML module is under /usr/lib/vibranium/qml" "$USR/lib/vibranium/qml/TextEditor/TextEditorController.qml"
t_file "shared QML is under /usr/lib/vibranium/qml" "$USR/lib/vibranium/qml/Vibranium/Common/Context/qmldir"
t_file "the package uwsm env template is staged" "$USR/share/vibranium/default/uwsm/env"
t_file "hidden desktop shadows are staged in the share tree" "$USR/share/vibranium/applications/hidden/foot.desktop"
t_file "the Text Editor desktop entry is installed in /usr/share/applications" "$USR/share/applications/org.vibranium.TextEditor.desktop"
t_file "the D-Bus activation service is installed" "$USR/share/dbus-1/services/org.vibranium.TextEditor.service"
t_file "the Document Viewer desktop entry is installed" "$USR/share/applications/org.vibranium.DocumentViewer.desktop"
t_file "the Document Viewer D-Bus activation service is installed" "$USR/share/dbus-1/services/org.vibranium.DocumentViewer.service"
t_file "the portal activation service is installed" "$USR/share/dbus-1/services/org.freedesktop.impl.portal.desktop.vibranium.service"
t_file "the ALPM hook is installed" "$USR/share/libalpm/hooks/vibranium-desktop.hook"
t_file "the refresh helper is installed under libexec" "$USR/libexec/vibranium/vibranium-refresh-databases"
t_file "the fixed root helper is installed under libexec" "$USR/libexec/vibranium/vb-sys"
t_file "the package version file is staged" "$USR/share/vibranium/version"
t_file "the QML cache key is staged" "$USR/share/vibranium/qml-cache-key.vibranium-core"
t_file "the udisks/udev rule ships from /usr/lib" "$USR/lib/udev/rules.d/99-backlight.rules"
t_no_file "su-bridge is retired" "$USR/local/bin/su-bridge"
t_file "the packaged user-hook helper is installed" "$USR/libexec/vibranium/vb-libalpm-hook"
t_file "the packaged user-hook helper library is installed" "$USR/libexec/vibranium/vb-libalpm-hook-lib"
for hook in 81-vscode-oss 82-vscode 83-vscode-insiders 84-vscodium 85-cursor; do
  t_file "the packaged $hook hook is installed" "$USR/share/libalpm/hooks/$hook.hook"
done
for removed in 70-spotify 80-discord 80-spotify; do
  t_no_file "the removed $removed hook is not packaged" "$USR/share/libalpm/hooks/$removed.hook"
done
t_no_file "the removed Spotify patch command is not packaged" "$USR/bin/vb-libalpm-patch-spotify"
t_no_file "the removed Discord patch command is not packaged" "$USR/bin/vb-libalpm-patch-discord"
t_contains "the editor hook uses the fixed packaged helper" \
  "Exec = /usr/libexec/vibranium/vb-libalpm-hook editor-code" \
  "$(<"$USR/share/libalpm/hooks/81-vscode-oss.hook")"
t_contains "the packaged helper rejects unknown actions" "unknown action" \
  "$("$USR/libexec/vibranium/vb-libalpm-hook" bogus 2>&1 || true)"
for removed in spotify discord; do
  t_contains "the packaged helper rejects the removed $removed action" "unknown action" \
    "$("$USR/libexec/vibranium/vb-libalpm-hook" "$removed" 2>&1 || true)"
done
out="$("$USR/libexec/vibranium/vb-libalpm-hook" editor-code 2>&1)" || hook_rc=$?
t_true "the packaged helper refuses direct non-root invocation" test "${hook_rc:-0}" -ne 0
t_contains "the refusal explains the hook invocation" "root" "$out"

t_section "paths contain no checkout or home leftovers"
HELLO="$USR/lib/systemd/user/vibranium-shell.service"
t_contains "the shell unit owns QS_CONFIG_PATH" "Environment=\"QS_CONFIG_PATH=/usr/share/vibranium/shell\"" "$(<"$HELLO")"
t_contains "the shell unit owns QML_IMPORT_PATH" "Environment=\"QML_IMPORT_PATH=/usr/lib/vibranium/qml:/usr/lib/vibranium/qml-host\"" "$(<"$HELLO")"
t_contains "the shell unit uses valid jemalloc syntax" "dirty_decay_ms:3000" "$(<"$HELLO")"
t_not_contains "the shell unit has no malformed jemalloc key" "dirty_decay_ms=3000" "$(<"$HELLO")"
t_not_contains "the shell unit has no generation stop hook" "ExecStopPost" "$(<"$HELLO")"
t_not_contains "the shell unit has no checkout path" "%h/.local" "$(<"$HELLO")"
LEFT="$(grep -R -n -E '%h/\.local|VIBRANIUM_NATIVE_ROOT|@EXECUTABLE@|@BINDIR@' "$USR/lib/systemd" "$USR/share/applications" "$USR/share/dbus-1" 2>/dev/null || true)"
t_empty "no staged unit or activation file keeps a checkout placeholder" "$LEFT"
t_contains "app units execute the selected runtime through the dispatcher" \
  "ExecStart=/usr/bin/vb-session-launch --exec vb-app-text-editor --dbus-activate" \
  "$(<"$USR/lib/systemd/user/app-org.vibranium.TextEditor.service")"
t_contains "the daemon unit executes the selected runtime through the dispatcher" \
  "ExecStart=/usr/bin/vb-session-launch --exec vibranium --daemon" \
  "$(<"$USR/lib/systemd/user/vibranium.service")"
t_contains "the preset enables the shell" "enable vibranium-shell.service" \
  "$(<"$USR/lib/systemd/user-preset/00-vibranium.preset")"
t_contains "the preset enables the package update timer" "enable vibranium-update.timer" \
  "$(<"$USR/lib/systemd/user-preset/00-vibranium.preset")"
t_contains "the package uwsm env points VIBRANIUM at the share root" 'export VIBRANIUM="/usr/share/vibranium"' \
  "$(<"$USR/share/vibranium/default/uwsm/env")"
t_contains "the package uwsm env points VIBRANIUM_PATH at /usr/bin" 'export VIBRANIUM_PATH="/usr/bin"' \
  "$(<"$USR/share/vibranium/default/uwsm/env")"
t_not_contains "the package uwsm env drops the generation layout" "VIBRANIUM_NATIVE_ROOT" \
  "$(<"$USR/share/vibranium/default/uwsm/env")"
t_contains "the desktop entry executes the selected runtime" \
  "Exec=/usr/bin/vb-session-launch --exec vb-app-text-editor %F" \
  "$(<"$USR/share/applications/org.vibranium.TextEditor.desktop")"
t_contains "the D-Bus service activates the selected runtime" \
  "Exec=/usr/bin/vb-session-launch --exec vb-app-text-editor --dbus-activate" \
  "$(<"$USR/share/dbus-1/services/org.vibranium.TextEditor.service")"
t_contains "the ALPM hook is path-triggered" "Type = Path" "$(<"$USR/share/libalpm/hooks/vibranium-desktop.hook")"
t_contains "the ALPM hook runs the packaged refresh helper" \
  "Exec = /usr/libexec/vibranium/vibranium-refresh-databases" \
  "$(<"$USR/share/libalpm/hooks/vibranium-desktop.hook")"

t_section "the staged Text Editor launches from package roots"
WORLD="$TMP/world"
mkdir -p "$WORLD/home" "$WORLD/config/vibranium" "$WORLD/run/vibranium" \
  "$WORLD/state" "$WORLD/cache" "$WORLD/data" "$WORLD/cwd"
chmod 700 "$WORLD/run" "$WORLD/run/vibranium"
printf '{}\n' > "$WORLD/config/vibranium/settings.json"
printf 'alpha\nbeta\ngamma\n' > "$WORLD/note.txt"
(
  cd "$WORLD/cwd" || exit 1
  env -i \
    "PATH=/usr/bin:/bin" "HOME=$WORLD/home" "LANG=C.UTF-8" "LC_ALL=C.UTF-8" \
    "XDG_CONFIG_HOME=$WORLD/config" "XDG_CACHE_HOME=$WORLD/cache" \
    "XDG_DATA_HOME=$WORLD/data" "XDG_STATE_HOME=$WORLD/state" \
    "XDG_RUNTIME_DIR=$WORLD/run" \
    "VIBRANIUM_RUNTIME=$WORLD/run/vibranium" \
    "VIBRANIUM_STATE=$WORLD/state" "VIBRANIUM_CACHE=$WORLD/cache" \
    "QT_QPA_PLATFORM=offscreen" "QT_FORCE_STDERR_LOGGING=1" \
    "VB_HOST_NO_JOURNAL=1" \
    timeout 60 "$USR/bin/vb-app-text-editor" --probe-open "$WORLD/note.txt" \
    < /dev/null > "$WORLD/open.log" 2>&1
)
t_eq "the staged Text Editor exits cleanly" "0" "$?"
t_contains "the staged Text Editor reports DONE=open" "KV DONE=open" "$(<"$WORLD/open.log")"
t_contains "the typed backend is ready from package roots" '"backend_ready":true' "$(<"$WORLD/open.log")"
t_contains "the staged run resolves the path" "\"path\":\"$WORLD/note.txt\"" "$(<"$WORLD/open.log")"

t_section "vb-setup installs user files from package paths"
SETUP="$TMP/setup-world"
mkdir -p "$SETUP/home" "$SETUP/fakebin"
cat > "$SETUP/fakebin/systemctl" <<'PY'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG:?}"
exit 0
PY
cat > "$SETUP/fakebin/xdg-mime" <<'PY'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_XDG_MIME_LOG:?}"
if [ "${1:-}" = "query" ] && [ "${2:-}" = "default" ] && [ "${3:-}" = "application/pdf" ]; then
  printf '%s\n' "chromium.desktop"
fi
exit 0
PY
chmod +x "$SETUP/fakebin/"*
run_setup() {
  env -i "PATH=$SETUP/fakebin:/usr/bin:/bin" "HOME=$SETUP/home" \
    "XDG_CONFIG_HOME=$SETUP/home/.config" "XDG_DATA_HOME=$SETUP/home/.local/share" \
    "XDG_STATE_HOME=$SETUP/home/.local/state" \
    "FAKE_SYSTEMCTL_LOG=$SETUP/systemctl.log" "FAKE_XDG_MIME_LOG=$SETUP/xdg-mime.log" \
    "$USR/bin/vb-setup" "$@"
}
mkdir -p "$SETUP/home/.config"
ln -s /nonexistent/vibranium-test-target "$SETUP/home/.config/starship.toml"
cat > "$SETUP/home/.config/mimeapps.list" <<'EOF'
[Default Applications]
x-scheme-handler/http=firefox.desktop
EOF
run_setup install > "$SETUP/install.log" 2>&1
t_eq "vb-setup install succeeds" "0" "$?"
t_true "a symlinked destination is skipped, not overwritten" test -L "$SETUP/home/.config/starship.toml"
t_contains "vb-setup installs the JetBrains Mono GTK default" \
  "gtk-font-name=JetBrains Mono 10" "$(<"$SETUP/home/.config/gtk-3.0/settings.ini")"
t_file "vb-setup persists the default gsettings through dconf" \
  "$SETUP/home/.config/dconf/user"
t_eq "the symlinked destination still points at its target" \
  "/nonexistent/vibranium-test-target" "$(readlink "$SETUP/home/.config/starship.toml")"
t_file "vb-setup installs the uwsm env from the package share" "$SETUP/home/.config/uwsm/env"
t_file "vb-setup installs default dotfiles" "$SETUP/home/.config/vibranium/environment"
t_file "vb-setup installs hidden desktop shadows" "$SETUP/home/.local/share/applications/foot.desktop"
t_file "vb-setup installs the packaged chromium entry" "$SETUP/home/.local/share/applications/chromium.desktop"
t_contains "the installed env is the package template" 'export VIBRANIUM="/usr/share/vibranium"' \
  "$(<"$SETUP/home/.config/uwsm/env")"
t_contains "vb-setup enables the preset user units" "--user enable" \
  "$(<"$SETUP/systemctl.log")"
t_contains "the preset enable list includes the shell" "vibranium-shell.service" \
  "$(<"$SETUP/systemctl.log")"
t_contains "vb-setup masks at-spi for the pilot" "--user mask at-spi-dbus-bus.service" \
  "$(<"$SETUP/systemctl.log")"
t_contains "first-run MIME defaults include the packaged editor id" \
  "default org.vibranium.TextEditor.desktop text/plain" "$(<"$SETUP/xdg-mime.log")"
t_contains "fresh-install MIME defaults assign audio to the Media Player" \
  "default org.vibranium.MediaPlayer.desktop audio/mpeg" "$(<"$SETUP/xdg-mime.log")"
t_contains "vb-setup configures the FileChooser portal backend" \
  "org.freedesktop.impl.portal.FileChooser=vibranium;gtk" \
  "$(cat "$SETUP/home/.config/xdg-desktop-portal/portals.conf" 2>/dev/null || true)"
t_contains "a type with no explicit association is still defaulted despite xdg-mime fallback" \
  "default org.vibranium.DocumentViewer.desktop application/pdf" "$(<"$SETUP/xdg-mime.log")"
t_eq "an explicit user mimeapps association is preserved" "0" \
  "$(grep -c '^default chromium\.desktop x-scheme-handler/http$' "$SETUP/xdg-mime.log" || true)"
printf 'user edit\n' > "$SETUP/home/.config/uwsm/env"
run_setup install > "$SETUP/install2.log" 2>&1
t_eq "a second install succeeds" "0" "$?"
t_eq "vb-setup never overwrites an existing user file" "user edit" \
  "$(cat "$SETUP/home/.config/uwsm/env")"
t_contains "status reports the modified file" "modified" "$(run_setup status 2>&1)"
rm -f "$SETUP/home/.config/vibranium/environment"
printf 'user foot edit\n' > "$SETUP/home/.config/foot/foot.ini"
printf '\n# packaged template update\n' >> "$USR/share/vibranium/config/foot/foot.ini"
run_setup install > "$SETUP/install3.log" 2>&1
t_eq "an install after a deleted managed file succeeds" "0" "$?"
t_false "a deleted managed file is not recreated" test -e "$SETUP/home/.config/vibranium/environment"
t_file "a changed template offers a .vbnew for a modified file" "$SETUP/home/.config/foot/foot.ini.vbnew"
rm -f "$SETUP/home/.config/foot/foot.ini.vbnew"
run_setup install > "$SETUP/install4.log" 2>&1
t_eq "a repeat install succeeds" "0" "$?"
t_false "a deleted .vbnew is not recreated for the same template" test -e "$SETUP/home/.config/foot/foot.ini.vbnew"
printf '\n# template v3\n' >> "$USR/share/vibranium/config/foot/foot.ini"
run_setup install > "$SETUP/install5.log" 2>&1
t_eq "a newer template after a skipped offer installs" "0" "$?"
t_contains "the newer offer appears after the deleted one" "# template v3" \
  "$(<"$SETUP/home/.config/foot/foot.ini.vbnew")"
printf '\n# template v4\n' >> "$USR/share/vibranium/config/foot/foot.ini"
run_setup install > "$SETUP/install6.log" 2>&1
t_eq "an install with an old .vbnew succeeds" "0" "$?"
t_eq "an old offered .vbnew is replaced by the newest template" \
  "$(<"$USR/share/vibranium/config/foot/foot.ini")" \
  "$(<"$SETUP/home/.config/foot/foot.ini.vbnew")"
printf 'user edited vbnew\n' > "$SETUP/home/.config/foot/foot.ini.vbnew"
printf '\n# template v5\n' >> "$USR/share/vibranium/config/foot/foot.ini"
run_setup install > "$SETUP/install7.log" 2>&1
t_eq "an install with a user-edited .vbnew succeeds" "0" "$?"
t_eq "a user-edited .vbnew is not overwritten" "user edited vbnew" \
  "$(<"$SETUP/home/.config/foot/foot.ini.vbnew")"
rm -f "$SETUP/home/.config/foot/foot.ini.vbnew"
run_setup install > "$SETUP/install8.log" 2>&1
t_eq "cleanup of an unrecorded .vbnew succeeds" "0" "$?"
t_contains "the deferred newer template is offered after cleanup" "# template v5" \
  "$(<"$SETUP/home/.config/foot/foot.ini.vbnew")"
run_setup remove > "$SETUP/remove.log" 2>&1
t_eq "vb-setup remove succeeds" "0" "$?"
t_file "remove keeps the user-modified file" "$SETUP/home/.config/uwsm/env"
t_false "remove deletes unmodified managed files" test -e "$SETUP/home/.config/vibranium/environment"

t_section "vb-setup keeps its manifest when installation stops halfway"
PARTIAL="$TMP/partial-world"
mkdir -p "$PARTIAL/home/.config/alacritty/alacritty.toml"
set +e
env -i "PATH=$USR/bin:/usr/bin:/bin" "HOME=$PARTIAL/home" \
  "XDG_CONFIG_HOME=$PARTIAL/home/.config" "XDG_DATA_HOME=$PARTIAL/home/.local/share" \
  "XDG_STATE_HOME=$PARTIAL/home/.local/state" "VB_SETUP_SKIP_SYSTEMD=1" \
  "$USR/bin/vb-setup" install > "$PARTIAL/install.log" 2>&1
PARTIAL_RC=$?
set -e
t_ne "a failing install exits nonzero" "0" "$PARTIAL_RC"
t_file "the partial-run manifest was saved" "$PARTIAL/home/.local/state/vibranium/setup/installed.tsv"
t_contains "the partial-run manifest records files copied before the failure" \
  "uwsm/env" "$(<"$PARTIAL/home/.local/state/vibranium/setup/installed.tsv")"

t_summary
