#!/bin/bash

declare -A mime_apps=(
  [x-scheme-handler/http]=chromium.desktop
  [x-scheme-handler/https]=chromium.desktop
  [x-scheme-handler/ytmusic]=org.vibranium.YtMusic.desktop
  [text/html]=chromium.desktop

  [application/pdf]=org.vibranium.DocumentViewer.desktop
  [application/epub+zip]=org.vibranium.DocumentViewer.desktop
  [application/x-mobipocket-ebook]=org.vibranium.DocumentViewer.desktop
  [application/vnd.amazon.ebook]=org.vibranium.DocumentViewer.desktop
  [application/vnd.comicbook+zip]=org.vibranium.DocumentViewer.desktop
  [application/vnd.ms-xpsdocument]=org.vibranium.DocumentViewer.desktop
  [application/oxps]=org.vibranium.DocumentViewer.desktop
  [application/x-fictionbook+xml]=org.vibranium.DocumentViewer.desktop

  [inode/directory]=org.vibranium.FileManager.desktop

  [audio/mpeg]=mpv.desktop
  [audio/flac]=mpv.desktop
  [audio/wav]=mpv.desktop
  [audio/ogg]=mpv.desktop
  [audio/opus]=mpv.desktop

  [text/plain]=org.vibranium.TextEditor.desktop
  [text/markdown]=nvim.desktop
  [inode/x-empty]=org.vibranium.TextEditor.desktop
  [text/x-shellscript]=nvim.desktop
  [application/json]=nvim.desktop
  [application/x-yaml]=nvim.desktop

  [application/x-bittorrent]=org.qbittorrent.qBittorrent.desktop
  [x-scheme-handler/magnet]=org.qbittorrent.qBittorrent.desktop
)

# The desktop entry owns the formats handled by the media player. A format
# that already names an explicit default above keeps that default: audio is
# listed by the player so it can be chosen in a file manager, but installing
# the shell must not silently replace the configured music player.
media_desktop=""
for candidate in \
  "$VIBRANIUM/../applications/org.vibranium.MediaPlayer.desktop" \
  "$VIBRANIUM/applications/org.vibranium.MediaPlayer.desktop" \
  "$VIBRANIUM/data/skel/applications/org.vibranium.MediaPlayer.desktop" \
  "$VIBRANIUM/src/apps/media-player/share/org.vibranium.MediaPlayer.desktop"; do
  if [[ -f "$candidate" ]]; then media_desktop="$candidate"; break; fi
done
media_types=()
if [[ -n "$media_desktop" ]]; then
  IFS=';' read -r -a media_types < <(sed -n 's/^MimeType=//p' "$media_desktop")
fi
for mime in "${media_types[@]}"; do
  # Audio is offered by the player's desktop entry but never made the default
  # here: a user who already chose a music player keeps it, and an explicit
  # mpv row above still wins on a fresh install.
  [[ "$mime" == audio/* ]] && continue
  [[ -n "${mime_apps[$mime]}" ]] && continue
  mime_apps["$mime"]=org.vibranium.MediaPlayer.desktop
done

for mime in "${!mime_apps[@]}"; do
  xdg-mime default "${mime_apps[$mime]}" "$mime"
done
