#!/bin/bash
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z ${VB_REPO_ROOT:-} ]]; then
  VB_REPO_ROOT="$(cd "$_HERE"/../../../.. && pwd)"
  export VB_REPO_ROOT
fi
# Suite: ipc-b-migrations - the in-tree callers moved with their owner verbs.
# The gateway behavior itself is driven from the JS suites; this suite pins
# the caller side: one literal path to the CLI, no parsed human reply, the
# two fallback defaults and the audio keybind spellings.

source "$VB_REPO_ROOT/tests/shell/lib/lib.sh"
source "$VB_REPO_ROOT/tests/shell/lib/harness.sh"

t_init "ipc-b-migrations" "callers and defaults follow the new app and audio verbs"

t_section "the media player desktop entry"

OLD_WRAPPER="$VIBRANIUM_DIR/src/commands/vb-app-imageviewer"
DESKTOP="$VIBRANIUM_DIR/src/apps/media-player/share/org.vibranium.MediaPlayer.desktop"
t_eq "the old zenity wrapper is gone" "false" \
  "$([ -e "$OLD_WRAPPER" ] && echo true || echo false)"
t_file "the desktop entry is present" "$DESKTOP"
t_file "the consolidated app migration is installed" \
  "$VIBRANIUM_DIR/migrations/1798900000.sh"
t_contains "the entry is named Media Player" 'Name=Media Player' "$(cat "$DESKTOP")"
t_contains "the entry activates the standalone app" \
  'DBusActivatable=true' "$(cat "$DESKTOP")"
t_contains "the entry execs the app binary" \
  'Exec=@EXECUTABLE@ %F' "$(cat "$DESKTOP")"
t_contains "the entry is a media player, not a photo viewer" 'Categories=AudioVideo;Player;Viewer;' "$(cat "$DESKTOP")"
t_contains "the entry advertises images" 'image/png' "$(cat "$DESKTOP")"
t_contains "the entry advertises video" 'video/mp4' "$(cat "$DESKTOP")"
t_contains "the entry advertises audio" 'audio/mpeg' "$(cat "$DESKTOP")"
t_not_contains "the entry does not name the wrapper" 'vb-app-imageviewer' "$(cat "$DESKTOP")"
t_not_contains "the entry does not open a chooser itself" 'zenity' "$(cat "$DESKTOP")"

t_section "volume clicks and settings fallbacks"

VOLUME="$SHELL_DIR/features/bar/modules/Volume/Volume.qml"
CATALOG="$SHELL_DIR/common/settings/catalog.jsonc"
t_eq "both volume clicks use the toggle spelling" "2" \
  "$(grep -c 'vb-shell app toggle audioSettings' "$VOLUME" || true)"
t_eq "both settings fallbacks use the toggle spelling" "2" \
  "$(grep -c 'vb-shell app toggle audioSettings' "$CATALOG" || true)"
t_eq "no old fallback remains in either" "0" \
  "$(grep -c 'vb-shell app audioSettings' "$VOLUME" "$CATALOG" | awk -F: '{ s += $2 } END { print s + 0 }')"
t_contains "SettingsLib substitutes only the two full keys" \
  'shell.statusbar.volumeMicRightClick' \
  "$(cat "$SHELL_DIR/common/settings/SettingsLib.js")"

t_section "audio keybinds"

MAIN="$VIBRANIUM_DIR/data/hypr/binds.lua"
USER="$VIBRANIUM_DIR/data/skel/config/hypr/hyprland.conf.d/binds.lua"
for old in voldown volup voltoggle mictoggle; do
  t_eq "the old $old spelling is gone from the shipped binds" "0" \
    "$(grep -c "audio $old" "$MAIN" "$USER" | awk -F: '{ s += $2 } END { print s + 0 }')"
done
t_contains "volume up uses the new action" '"audio.volume.up"' "$(cat "$MAIN")"
t_contains "volume down uses the new action" '"audio.volume.down"' "$(cat "$MAIN")"
t_contains "volume mute uses the new action" '"audio.volume.toggle"' "$(cat "$MAIN")"
t_contains "mic mute uses the new action" '"audio.microphone.toggle"' "$(cat "$MAIN")"
t_contains "the microphone rename is documented" 'microphone down/microphone up' "$(cat "$USER")"
t_contains "the set N -> volume set N rename is documented" 'volume set N' "$(cat "$MAIN")"

t_section "catalog rows the CLI depends on"

catalog_rows() {
  node - "$SHELL_DIR" <<'NODE'
const path = require('path')
const fs = require('fs')
// Read the catalog as data: a target missing here cannot be returned by the
// router even when the owner has registered its closure.
const dir = process.argv[2]
const src = fs.readFileSync(path.join(dir, 'common/text/IpcCatalog.js'), 'utf8')
const ids = ['audio.volume.up', 'audio.volume.down', 'audio.volume.set', 'audio.sink.list',
  'audio.stream.route', 'audio.stream.route-status', 'appLauncher.plugin.list', 'appLauncher.history.show',
  'appLauncher.plugin.command.calc.eval',
  'appLauncher.plugin.command.websearch.url']
const missing = ids.filter(id => !src.includes('"' + id + '"'))
if (missing.length !== 0) console.error('missing catalog rows: ' + missing.join(','))
process.exit(missing.length === 0 ? 0 : 1)
NODE
}
t_status "the B rows exist in the catalog" 0 catalog_rows

# The app verbs left the QS catalog with the AppHost retirement: the
# vb-shell D-Bus client owns their fixed tables now, and the toggle
# spelling the volume clicks use above routes through it.
VB_SHELL="$VIBRANIUM_DIR/src/commands/vb-shell"
t_contains "the client knows the mediaPlayer verbs" '"openPath": {' "$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "mediaPlayer": {/,/    "canvas": {/p')"
t_contains "the client knows the canvas verbs" '"openPath": {' "$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "canvas": {/,/    "paint": {/p')"
t_contains "the client knows the audioSettings tabs" '"openTab": {' "$(sed -n '/_APP_CALL_SPEC = {/,/^}/p' "$VB_SHELL" | sed -n '/    "audioSettings": {/,/    "mediaPlayer": {/p')"
t_contains "the client holds the toggle route" '"toggle"' "$(<"$VB_SHELL")"

t_summary
