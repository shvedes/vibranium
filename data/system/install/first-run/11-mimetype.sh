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

  [application/x-vibranium-canvas]=org.vibranium.Canvas.desktop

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
# that already names an explicit default above keeps that default; otherwise
# the native Media Player becomes the fresh-install handler.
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
  [[ -n "${mime_apps[$mime]}" ]] && continue
  mime_apps["$mime"]=org.vibranium.MediaPlayer.desktop
done

for mime in "${!mime_apps[@]}"; do
  xdg-mime default "${mime_apps[$mime]}" "$mime"
done
