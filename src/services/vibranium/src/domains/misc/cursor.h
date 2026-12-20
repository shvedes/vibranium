#pragma once

// Cursor themes: discovery, GTK fallbacks and the system apply fan-out.

#include <map>
#include <string>
#include <vector>

namespace vb::cursor {

// One theme folder: display name and the Xcursor sizes of the first
// regular file in cursors/ (empty when that file does not parse).
struct ThemeInfo {
    std::string folder;
    std::string display;
    std::vector<int> sizes;
};

// /usr/share/icons, $XDG_DATA_HOME/icons, ~/.icons (later roots win).
std::vector<std::string> defaultSearchDirs();
// Folders with a cursors/ dir, deduped by folder, sorted bytewise.
std::vector<ThemeInfo> discover(const std::vector<std::string> &searchDirs);
const ThemeInfo *find(const std::vector<ThemeInfo> &themes, const std::string &folder);
// Nearest available size, ties to the smaller.
int nearestSize(const std::vector<int> &sizes, int wanted);

// GtkSettings.parseIni: key opens the line, first occurrence wins,
// whitespace trimmed, one double-quote pair stripped.
std::map<std::string, std::string> parseGtkIni(const std::string &text);
std::string gtkThemeOf(const std::map<std::string, std::string> &ini);
bool gtkSizeOf(const std::map<std::string, std::string> &ini, int *out);

// The fan-out for a committed pair: default index.theme Inherits,
// GTK 2/3/4, ~/.Xresources, Hyprland setcursor over IPC, GIO GSettings
// and the D-Bus activation/systemd user environment. Best effort;
// false only when the theme directory itself is missing.
bool applySystem(const std::string &theme, int size);

} // namespace vb::cursor
